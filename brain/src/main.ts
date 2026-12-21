import { query, type Query, type SDKUserMessage } from '@anthropic-ai/claude-agent-sdk'
import { HEED, IGNORE, SYSTEM_PROMPT } from './prompt.ts'
import * as advisor from './advisor.ts'
import { index, reflexes } from './guides.ts'
import * as history from './history.ts'
import * as listener from './listener.ts'
import * as notes from './notes.ts'
import * as outgoing from './outgoing.ts'
import { makeMacServer, startTurn, whenForgotten } from './tools.ts'
import * as todos from './todos.ts'
import * as schedule from './schedule.ts'
import { webHooks, whenSearched } from './web.ts'
import * as work from './work.ts'
import { listen, send, settle, type Follow, type Place, type Screen } from './wire.ts'

const MODEL = process.env.LIPSYNC_MODEL || 'claude-opus-5-5'
type Effort = 'low' | 'medium' | 'high' | 'xhigh' | 'max'
const DEPTH: Effort[] = ['low', 'medium', 'high', 'xhigh', 'max']
// 조작은 빠르게 한다. 깊이 생각할 일은 감독이 맡고, 감독이 되돌려 보낸 뒤에는 비서도 더 깊이 생각한다.
/** 한 차례에 모델이 주고받을 수 있는 횟수. 판단이 아니라 사용량을 지키는 한도다. */
const MAX_TURNS = Number(process.env.LIPSYNC_MAX_TURNS) || 100
const EFFORT = (process.env.LIPSYNC_EFFORT || 'low') as Effort
// 감독이 돌려보낸 뒤에는 한 단계 깊게 생각한다. 사용자가 더 깊게 골라 뒀으면 그대로 둔다.
const EFFORT_AFTER_RETURN = (process.env.LIPSYNC_EFFORT_RETURNED || DEPTH[Math.max(DEPTH.indexOf(EFFORT), 1)]) as Effort
let deeper = false
// 화면 이미지가 쌓이면 느려지고 사용량이 늘어, 이만큼 쌓이면 쉬는 틈에 새 세션으로 바꾼다.
const MAX_IMAGES = Number(process.env.LIPSYNC_MAX_IMAGES) || 40
const MEMORY_TURNS = 15

/** 실행 중에도 새 메시지를 밀어 넣을 수 있는 입력 흐름. */
class Inbox implements AsyncIterable<SDKUserMessage> {
  private queue: SDKUserMessage[] = []
  private wake: (() => void) | null = null
  private closed = false

  push(m: SDKUserMessage) {
    this.queue.push(m)
    this.wake?.()
  }

  close() {
    this.closed = true
    this.wake?.()
  }

  async *[Symbol.asyncIterator]() {
    while (true) {
      const next = this.queue.shift()
      if (next) {
        yield next
        continue
      }
      if (this.closed) return
      await new Promise<void>((r) => (this.wake = r))
      this.wake = null
    }
  }
}

/** 새 세션에 넘길 최근 일. 비서의 답은 실행 중에만 기억하고 파일에는 남기지 않는다. */
let recent: (history.Entry & { answer?: string })[] = []
let saids: string[] = []
let answers: string[] = []
let forgetting = false
let renewSoon = false
/** 도구 없이 시작된 대화가 연달아 몇 번인지. */
let toolless = 0

function loadRecent() {
  try {
    history.prune()
    recent = history.all().slice(-MEMORY_TURNS)
  } catch (e) {
    console.error('작업 기록을 읽지 못함:', e)
  }
}

/** 한 명령이 끝났을 때 기록한다. 혼잣말로 보고 넘긴 말은 남기지 않는다. */
function closeTurn(): string {
  const entry = { at: new Date().toISOString(), said: saids.join(' / '), did: startTurn() }
  const answer = answers.join(' ')
  saids = []
  answers = []
  if (forgetting) {
    forgetting = false
    return answer
  }
  if (!entry.said || (!entry.did.length && !answer)) return answer
  recent.push({ ...entry, answer })
  if (recent.length > MEMORY_TURNS) recent.shift()
  try {
    history.add(entry)
  } catch (e) {
    console.error('작업 기록을 저장하지 못함:', e)
  }
  return answer
}

/** 끝났다고 표시되지 않은 일이 있으면 앱에게 이어서 시키게 한다. Claude 가 잊어도 빠지지 않는다. */
let nudged = ''
let nudges = 0
let trouble = false
let troubles = 0
const KEEP_MARK = '[앱 알림] 계속하는 일의 다음 차례다.'
const NUDGE_MARK = '[앱 알림] 끝났다고 표시되지 않은 할 일이 있다.'
/** 사용자가 정지 단추나 Esc 두 번으로 전부 멈췄다. 사용자가 다시 시킬 때까지 스스로 이어 가지 않는다. */
let stopped = false
/** 계속하는 일에서 아무것도 하지 않고 끝난 차례가 몇 번 이어졌는지. */
let idleTurns = 0
const keepText = (t: todos.Todo, more: string) =>
  `${KEEP_MARK}${more}\n${todos.text([t])}\n${work.planText() && work.planText() + '\n'}계획의 '지금 할 것' 맨 위부터 한다. 차례는 '지금 할 것'을 다 했거나 남은 것이 모두 기다려야 하는 것일 때 끝난다. 그때 새로 알게 된 것을 learn 으로 적고 keep 으로 진행을 적은 뒤 마친다. 크게 달라진 것이 없으면 (무시) 만 답한다.`
function afterTurn(answer: string) {
  if (stopped) {
    // 멈추는 사이 끝나 가던 차례가 일을 다시 열어 놓았을 수 있다. 다시 멈춤으로 적고, 이어서 시키지 않는다.
    todos.pauseAll('사용자가 멈춤')
    nudges = 0
    trouble = false
    return
  }
  const left = todos.pending()
  if (!left.length) {
    nudges = 0
    const goal = todos.keeping()
    if (!goal) {
      trouble = false
      return
    }
    if (trouble) {
      trouble = false
      if (++troubles > 2) {
        troubles = 0
        todos.pauseAll('Claude 오류로 멈춤')
        say('Claude 오류가 이어져서 계속하던 일을 멈췄어요. "계속해"라고 하시면 다시 할게요.')
        return
      }
      send({ t: 'continue', text: keepText(goal, ''), after: 300 })
      return
    }
    troubles = 0
    // 사용자가 정한 시간이 다 됐으면 다음 차례를 시키지 않고 마무리하게 한다.
    if (goal.until && Date.now() >= goal.until) {
      todos.set(goal.id, { state: 'done' })
      send({ t: 'continue', text: `[앱 알림] 사용자가 정한 시간이 다 돼서 계속하던 일을 끝낸다: ${goal.what}\n하던 것을 마무리하고(저장할 것은 저장) 그동안 한 것을 짧게 알린다. 방금 이미 마무리하고 알렸으면 (무시) 만 답한다.` })
      return
    }
    // 물어봤어도 사용자가 자리를 비웠을 수 있다. 기다려 보고 안전한 쪽으로 이어 간다.
    const asked = /\?\s*$/.test(answer)
    // 아무것도 하지 않고 끝난 차례가 이어지면 다음 차례를 점점 늦춘다. 할 것이 없는데 몇 초마다 다시 부르면 헛돈다.
    idleTurns = !work.acted() && !answer.replaceAll(IGNORE, '').trim() ? idleTurns + 1 : 0
    const rest = idleTurns ? Math.min(300, 15 * 2 ** (idleTurns - 1)) : 0
    send({ t: 'continue', text: keepText(goal, asked ? ' 물어본 것에 대답이 없으니 돈이 들지 않고 되돌릴 수 있는 쪽으로 한다.' : ''), after: asked ? 60 : Math.max(goal.wait ?? 3, rest) })
    return
  }
  // 사용자에게 물어본 것이면 대답을 기다린다.
  if (/\?\s*$/.test(answer)) return
  const list = todos.text(left)
  nudges = list === nudged ? nudges + 1 : 1
  nudged = list
  if (nudges > 2) {
    todos.pauseAll('이어서 했지만 끝내지 못함')
    nudges = 0
    say(`아직 끝내지 못한 일이 있어요: ${left.map((t) => t.what).join(', ')}`)
    return
  }
  send({ t: 'continue', text: `${NUDGE_MARK} 이미 끝난 것은 todo 로 표시하고, 남은 것은 이어서 한다. 남은 것이 없으면 (무시) 만 답한다.\n${list}` })
}

/** 앱이 바로 처리한 명령. 다음 말과 함께 알려 준다. */
let asides: string[] = []
function onNote(said: string, place?: Place) {
  const where = place ? history.placeLine(place) : ''
  const entry = { at: new Date().toISOString(), said, did: where ? [where] : [] }
  recent.push(entry)
  if (recent.length > MEMORY_TURNS) recent.shift()
  asides.push(history.line(entry))
  if (asides.length > 10) asides.shift()
  try {
    history.add(entry)
  } catch (e) {
    console.error('작업 기록을 저장하지 못함:', e)
  }
}

function pastText(): string {
  if (!recent.length) return ''
  return `[지난 기록]\n${recent.map((e) => history.line(e) + (e.answer ? ` | 비서의 답: ${e.answer.slice(0, 300)}` : '')).join('\n')}\n\n`
}

let inbox: Inbox
let session: Query
let images = 0
let unanswered = 0
let carryOver = ''
let held = ''
let shownIndex: string | null = null

function childEnv(): Record<string, string | undefined> {
  const env: Record<string, string | undefined> = { ...process.env }
  // API 키가 있으면 장기 토큰보다 먼저 쓰이므로 제거한다.
  delete env.ANTHROPIC_API_KEY
  delete env.ANTHROPIC_AUTH_TOKEN
  env.CLAUDE_CODE_DISABLE_AUTO_MEMORY = '1'
  env.ENABLE_CLAUDEAI_MCP_SERVERS = 'false'
  return env
}

function open() {
  inbox = new Inbox()
  images = 0
  shownIndex = null
  notes.forgetShown()
  session = query({
    prompt: inbox,
    options: {
      model: MODEL,
      effort: EFFORT,
      systemPrompt: SYSTEM_PROMPT,
      tools: ['WebSearch', 'WebFetch'],
      hooks: { ...webHooks, Stop: [work.finish] },
      mcpServers: { mac: makeMacServer() },
      strictMcpConfig: true,
      allowedTools: ['mcp__mac', 'WebSearch', 'WebFetch'],
      // 헤매다가 끝없이 쓰지 않게 한다.
      maxTurns: MAX_TURNS,
      permissionMode: 'dontAsk',
      settingSources: [],
      persistSession: false,
      env: childEnv(),
      stderr: (line) => console.error(line),
    },
  })
  void read(session)
}

function say(raw: string) {
  // 상태 바는 마크다운을 그리지 않는다. 굵게 표시가 새어 나오면 걷어 낸다.
  const text = raw.replaceAll('**', '')
  answers.push(text)
  send({ t: 'say', text })
}

async function read(current: Query) {
  try {
    for await (const m of current) {
      if (m.type === 'system' && m.subtype === 'init') {
        const tools = m.tools.filter((t) => t.startsWith('mcp__mac')).length
        console.error(`대화 시작: 맥 도구 ${tools}개`)
        if (tools) toolless = 0
        else if (++toolless <= 2) renewSoon = true
        else send({ t: 'error', message: '맥을 조작하는 도구가 연결되지 않았습니다. 앱을 껐다 켜 주세요.', auth: false })
      } else if (m.type === 'assistant') {
        if (m.error) {
          trouble = true
          send({ t: 'error', message: describe(m.error), auth: m.error === 'authentication_failed' })
          continue
        }
        // 들은 말을 자기에게 한 말로 받아들였는지 앱에 알린다. 무시한다고 쓰면 가장 먼저 들은 말을, 그 밖에 움직이거나 답하면 남은 말 모두를 가린다.
        if (heardOpen.length) {
          const texts = m.message.content.filter((b) => b.type === 'text').map((b) => b.text)
          const said = (mark: string) => texts.some((t) => t.includes(mark))
          const settle = (heeded: boolean) => {
            const { uid } = heardOpen.shift()!
            console.error(`들은 말 ${uid}: ${heeded ? '받아들임' : '무시함'}`)
            send({ t: 'heard', uid, heeded })
          }
          if (said(IGNORE)) settle(false)
          else if (heardOpen[0]!.during) {
            // 하던 일 도중의 말은 그 말을 보기 전에 정한 조작이 먼저 나올 수 있다. 표시를 했을 때만 받아들인 것으로 본다.
            if (said(HEED)) settle(true)
          } else if (m.message.content.some((b) => b.type === 'tool_use') || texts.some((t) => t.replaceAll(IGNORE, '').trim())) {
            while (heardOpen.length && !heardOpen[0]!.during) settle(true)
          }
        }
        for (const block of m.message.content) {
          if (block.type === 'tool_use') {
            images++
            held = ''
          }
          if (block.type !== 'text') continue
          const text = block.text.replaceAll(IGNORE, '').replaceAll(HEED, '').trim()
          if (!text) continue
          if (handing) {
            handoff += `${text}\n`
            continue
          }
          // 답은 차례가 끝날 때 한 번만 내보낸다. 뒤에 조작이 이어지면 그 글은 시작을 알리는 말이나 혼잣말이라 버린다.
          held = text
        }
      } else if (m.type === 'result') {
        unanswered = 0
        heardOpen = []
        if (handing) {
          handing = false
          halting = false
          held = ''
          const left = handoff.trim().slice(0, 4000)
          console.error(`인수인계: ${left.slice(0, 300) || '(없음)'}`)
          renew()
          if (left) carryOver += `[인수인계. 앞 대화의 당신이 남긴 것이다. 화면은 그 뒤 바뀌었을 수 있으니 지금 화면을 믿는다]\n${left}\n\n`
          const queued = [...afterHandoff, ...afterHalt]
          afterHandoff = []
          afterHalt = []
          for (const run of queued) run()
          return
        }
        if (deeper) {
          deeper = false
          current.applyFlagSettings({ effortLevel: EFFORT }).catch((e) => console.error('생각 깊이를 되돌리지 못함:', e))
        }
        if (halting) {
          // 멈춘 차례의 답은 버린다. 한 일과 들은 말은 그대로 두고, 멈추게 한 말을 이어서 넘긴다.
          held = ''
          halting = false
          send({ t: 'halted' })
          const queued = afterHalt
          afterHalt = []
          for (const run of queued) run()
          continue
        }
        const unseen = work.wentUnseen()
        const better = work.fixedAnswer()
        if (better) held = better
        if (held) say(unseen ? `${held} 다만 결과를 따로 확인하지는 못했습니다.` : held)
        held = ''
        const answer = closeTurn()
        // 한도에 닿아 끊겼을 때도 어디까지 했는지는 모델이 사실대로 말한다.
        // 계속하는 일은 한도에 닿아도 끊지 않는다. 일지가 이어 주므로 대화만 새로 바꿔 계속한다.
        if (m.subtype === 'error_max_turns') {
          if (todos.keeping()) renewSoon = true
          else send({ t: 'say', text: (await work.wrapUp()) || '너무 오래 걸려서 여기서 멈췄습니다.' })
        }
        work.rest()
        send({ t: 'idle' })
        afterTurn(answer)
        if (renewSoon) renew()
        else if (images >= MAX_IMAGES) askHandoff()
      }
    }
  } catch (e) {
    if (current !== session) return
    const message = e instanceof Error ? e.message : String(e)
    send({ t: 'error', message, auth: /auth|401|token/i.test(message) })
    work.rest()
    send({ t: 'idle' })
    unanswered = 0
    closeTurn()
    renew()
  }
}

function describe(error: string): string {
  switch (error) {
    case 'authentication_failed': return '토큰이 거부됐습니다. 메뉴에서 토큰을 바꿔 주세요.'
    case 'rate_limit': return '구독 사용 한도에 도달했습니다.'
    case 'overloaded': return 'Claude 서버가 혼잡합니다.'
    default: return `Claude 오류: ${error}`
  }
}

/**
 * 대화가 길어져 새로 열 때, 무엇을 넘길지는 코드가 고르지 않고 비서가 직접 쓴다.
 * 기록과 할 일 목록과 노트만으로는 그동안 이해한 것과 하려던 까닭이 넘어가지 않는다.
 */
const HANDOFF = `[앱 알림] 이 대화가 길어져 곧 새 대화로 넘어간다. 새 대화의 당신은 지금까지 본 화면과 한 일을 기억하지 못한다. 이어받을 수 있게 인수인계를 쓴다. 도구는 쓰지 않고 글만 쓴다. 사용자에게 전해지지 않는다.
- 사용자가 바라는 것과 지금까지 된 것
- 이 프로그램에 대해 이해한 것 가운데 노트에 아직 없는 것
- 지금 화면이 어떤 상태인지
- 다음에 하려던 것과 그 까닭, 해 봤는데 안 된 것
- 사용자가 한 말 가운데 계속 지켜야 할 것
스무 줄 안으로 쓴다.`
let handing = false
let handoff = ''
let afterHandoff: (() => void)[] = []

function askHandoff() {
  handing = true
  handoff = ''
  unanswered++
  inbox.push({ type: 'user', parent_tool_use_id: null, message: { role: 'user', content: [{ type: 'text' as const, text: HANDOFF }] } })
}

function renew() {
  const old = inbox
  renewSoon = false
  carryOver = pastText()
  asides = []
  open()
  old.close()
}

/** 사용자가 말로 멈췄을 때, 하던 차례가 실제로 끝난 뒤에 그 말을 넘긴다. */
let halting = false
let afterHalt: (() => void)[] = []
/** 비서가 아직 받아들였는지 무시했는지 드러내지 않은 말들. */
let heardOpen: { uid: number; during: boolean }[] = []

/** 듣는 담당에게 물어 놓고 답을 기다리는 말의 수. */
let judging = 0

/**
 * gate: 마이크로 들은 말이라 듣는 담당이 먼저 가려야 하면 'ask', 이미 비서에게 한 말로 가렸으면 'heeded',
 * 가리지 않았거나 가리지 못해 비서가 직접 가리면 'none'.
 */
function onUser(text: string, screen: Screen, fromApp: boolean, follow?: Follow, halted = false, uid?: number, gate: 'ask' | 'heeded' | 'none' = 'none') {
  // 인수인계를 쓰는 동안 들어온 말은 새 대화에서 받는다.
  if (handing) {
    afterHandoff.push(() => onUser(text, screen, fromApp, follow, halted, uid, gate))
    return
  }
  // 마이크로 들은 말은 비서에게 넘기기 전에 듣는 담당이 가린다. 멈추라는 말은 기다리지 않고 바로 넘긴다.
  if (gate === 'ask' && !fromApp && !halted && uid !== undefined && listener.enabled) {
    judging++
    const heard = {
      text,
      working: unanswered > 0,
      doing: saids.join(' / ') || (todos.keeping()?.what ?? ''),
      todos: todos.text(),
      lastAnswer: answers.at(-1) ?? recent.at(-1)?.answer ?? '',
      before: follow && { text: follow.before, after: follow.after },
    }
    void listener.judge(heard).catch(() => null).then((verdict) => {
      judging--
      if (verdict === false) {
        console.error(`들은 말 ${uid}: 무시함`)
        send({ t: 'heard', uid, heeded: false })
        // 앱은 말을 넘기며 일하는 중으로 바꿔 두었다. 하던 일도, 가리는 중인 다른 말도 없으면 쉬는 것으로 되돌린다.
        if (unanswered === 0 && judging === 0 && !handing && !halting) send({ t: 'idle' })
        return
      }
      if (verdict === true) {
        // 앱이 하던 조작을 멈추고 이 말을 기다리게, 비서에게 넘기기 전에 먼저 알린다.
        console.error(`들은 말 ${uid}: 받아들임`)
        send({ t: 'heard', uid, heeded: true })
      }
      onUser(text, screen, fromApp, follow, halted, uid, verdict ? 'heeded' : 'none')
    })
    return
  }
  // 멈추기 전에 예약해 둔 "이어서 하기"가 뒤늦게 오면 버린다. 사용자가 직접 시킨 말이 오면 멈춤은 풀린다.
  if (fromApp && stopped && (text.startsWith(KEEP_MARK) || text.startsWith(NUDGE_MARK))) return
  if (!fromApp) stopped = false
  if (!fromApp) idleTurns = 0
  if (halted && unanswered > 0 && !halting) {
    halting = true
    session.interrupt().catch((e) => console.error('중단 실패:', e))
  }
  if (halting) {
    afterHalt.push(() => onUser(text, screen, fromApp, follow, halted, uid, gate))
    return
  }
  send({ t: 'busy' })
  const during = unanswered > 0 && saids.length > 0
  unanswered++
  if (uid !== undefined && !fromApp && gate !== 'heeded') heardOpen.push({ uid, during: during && !halted })
  if (screen.image) images++
  const guides = index()
  // 바뀌었을 때만 다시 알려 준다.
  const known = guides === shownIndex ? '' : `[익힌 사용법 목록]\n${guides || '없음'}\n\n`
  shownIndex = guides
  const [, app = '', window = ''] = screen.text.match(/^이 모니터의 앞쪽 앱: (.*?)(?: \/ 창: (.*))?$/m) ?? []
  const own = notes.forPlace({ app, window, document: '' })
  // 앞에 있지 않은 프로그램에 대해 아는 것도 쓸 수 있게, 노트가 있는 프로그램의 이름을 알려 준다.
  const noted = notes.names()
  const have = noted.length ? `[노트가 있는 프로그램] ${noted.join(', ')}\n\n` : ''
  const lessons = own ? `${own}\n\n` : ''
  const quick = reflexes(app)
  const saved = quick ? `[저장해 둔 빠른 규칙. reflex 의 load 로 바로 돌린다]\n${quick}\n\n` : ''
  const done = asides.length ? `[앱이 바로 처리한 명령. 이미 끝났다]\n${asides.join('\n')}\n\n` : ''
  asides = []
  const todo = todos.text()
  const plan = todo ? `[할 일 목록]\n${todo}\n\n` : ''
  const label = fromApp ? '앱이 보낸 소식' : halted ? '사용자가 말해서 앱이 조작을 멈췄다' : during ? '하던 일 도중에 들어온 사용자의 말' : '사용자의 말'
  // 말이 끊겨 들어왔는지는 사실만 알려 주고 비서가 정한다.
  // 하던 일 도중의 말은 대꾸 없이 일만 이어 가면 받아들였는지 알 수 없다.
  const aside = gate === 'heeded' ? '\n(듣는 담당이 당신에게 한 말로 가렸다.)' : during && !fromApp && !halted ? `\n(당신에게 한 말이 아니면 ${IGNORE}, 당신에게 한 말이면 ${HEED} 이라고 먼저 한 번 쓴다. 그러고 나서 하던 일을 잇거나 그 말대로 한다.)` : ''
  const gap = !fromApp && follow ? `\n(바로 앞에 들은 말: "${follow.before}". 그 말이 끝나고 ${follow.after.toFixed(1)}초 뒤에 이 말이 시작됐다.)` : ''
  const body = `${carryOver}${done}${known}${have}${lessons}${saved}${plan}[지금] ${new Date().toLocaleString('sv-SE')}\n\n[${label}]\n${text}${gap}${aside}\n\n[현재 화면]\n${screen.text}`
  carryOver = ''
  const repeat = text.startsWith(KEEP_MARK)
  if (!repeat) saids.push(fromApp ? text.split('\n')[0]!.slice(0, 360) : text)
  work.begin(repeat ? `(앱이 시킨 다음 차례) 계속하는 일: ${todos.keeping()?.what ?? ''}` : saids.join(' / '), app, repeat)
  inbox.push({
    type: 'user',
    parent_tool_use_id: null,
    message: {
      role: 'user',
      content: [
        ...(screen.image
          ? [{ type: 'image' as const, source: { type: 'base64' as const, media_type: 'image/jpeg' as const, data: screen.image } }]
          : []),
        { type: 'text' as const, text: body },
      ],
    },
  })
}

whenForgotten((gone) => {
  recent = gone ? recent.filter((e) => !gone(e)) : []
  if (!gone) todos.forgetFinished()
  forgetting = true
  // 이 세션이 아직 기억하고 있으므로 끝나는 대로 새로 시작한다.
  renewSoon = true
})
loadRecent()
carryOver = pastText()
whenSearched((q) => work.record(`찾아봄: ${q}`))
work.whenReturned(() => {
  if (deeper || EFFORT_AFTER_RETURN === EFFORT) return
  deeper = true
  session.applyFlagSettings({ effortLevel: EFFORT_AFTER_RETURN }).catch((e) => console.error('생각 깊이를 올리지 못함:', e))
})
open()
advisor.warm()
listener.warm()
listen((m) => {
  switch (m.t) {
    case 'user': return onUser(m.text, m.screen, m.fromApp === true, m.follow, m.halted === true, m.uid, m.spoken === true ? 'ask' : 'none')
    case 'judge':
      void work.approval(m.what, m.text).then((ok) => send({ t: 'judged', ok, text: m.text }), () => send({ t: 'judged', ok: null, text: m.text }))
      return
    case 'watched': return todos.watched(m.id, m.ok ? 'done' : 'failed')
    case 'began': return schedule.started(m.id)
    case 'unschedule':
      try {
        schedule.remove(m.id)
      } catch (e) {
        console.error('일정을 취소하지 못함:', e)
      }
      return
    case 'untrust': return outgoing.untrust(m.host)
    case 'permit':
      void work.permitted(m.what, m.allowed).then((ok) => send({ t: 'permitted', ok }), () => send({ t: 'permitted', ok: false }))
      return
    case 'result': return settle(m)
    case 'note': return onNote(m.said, m.place)
    case 'forget':
      recent = []
      asides = []
      todos.forgetFinished()
      if (unanswered > 0) {
        forgetting = true
        renewSoon = true
      } else renew()
      return
    case 'interrupt':
      stopped = true
      if (unanswered > 0 && saids.length && !todos.pending().length) todos.add(saids.join(' / '), 'now')
      todos.pauseAll('사용자가 멈춤')
      if (unanswered > 0) session.interrupt().catch((e) => console.error('중단 실패:', e))
  }
})
schedule.start()
send({ t: 'ready' })
session!.supportedModels().then(
  (all) => send({
    t: 'models',
    items: all.map((m) => ({ value: m.resolvedModel ?? m.value, name: m.displayName, about: m.description, efforts: m.supportsEffort === false ? [] : m.supportedEffortLevels ?? DEPTH })),
    model: MODEL,
    effort: EFFORT,
  }),
  (e) => console.error('모델 목록을 받지 못함:', e),
)

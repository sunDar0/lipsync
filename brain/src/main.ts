import { query, type Query, type SDKUserMessage } from '@anthropic-ai/claude-agent-sdk'
import { IGNORE, SYSTEM_PROMPT } from './prompt.ts'
import { index } from './guides.ts'
import * as history from './history.ts'
import * as notes from './notes.ts'
import { heard, makeMacServer, reflected, startTurn, whenForgotten, worthReflecting } from './tools.ts'
import * as todos from './todos.ts'
import { webHooks } from './web.ts'
import { finish, unfinished } from './work.ts'
import { listen, send, settle, type Place, type Screen } from './wire.ts'

const MODEL = process.env.MOONWALK_MODEL || 'claude-opus-5-5'
// 화면 이미지가 쌓이면 느려지고 사용량이 늘어, 이만큼 쌓이면 쉬는 틈에 새 세션으로 바꾼다.
const MAX_IMAGES = Number(process.env.MOONWALK_MAX_IMAGES) || 40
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
const keepText = (t: todos.Todo, more: string) =>
  `${KEEP_MARK}${more}\n${todos.text([t])}\n한 차례는 조작 열 번 안팎으로 한다. 예상과 달랐던 것과 새로 알게 된 것을 learn 으로 적은 뒤, keep 으로 진행을 적고 마친다. 크게 달라진 것이 없으면 (무시) 만 답한다.`
/** 헤맸거나 길었던 일은 답을 마친 뒤 한 번 되돌아보게 한다. 배우는 일을 Claude 의 기억에 맡기지 않는다. */
const REFLECT_MARK = '[앱 알림] 방금 한 일을 되돌아본다.'
const REFLECT = `${REFLECT_MARK} 화면은 조작하지 않는다. 예상과 달랐던 것, 실패한 까닭, 더 빨랐을 방법, 사용자가 고쳐 준 것 가운데 다음에 도움이 될 것만 learn 으로 그 프로그램의 노트에 적는다. 이미 적힌 것이나 누구나 아는 것은 적지 않는다. 답은 (무시) 만 한다.`
function afterTurn(answer: string) {
  const left = todos.pending()
  if (!left.length) {
    nudges = 0
    const goal = todos.keeping()
    if (!goal) {
      if (trouble) trouble = false
      else if (worthReflecting() && !/\?\s*$/.test(answer)) {
        reflected()
        send({ t: 'continue', text: REFLECT, after: 1 })
      }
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
    // 물어봤어도 사용자가 자리를 비웠을 수 있다. 기다려 보고 안전한 쪽으로 이어 간다.
    const asked = /\?\s*$/.test(answer)
    send({ t: 'continue', text: keepText(goal, asked ? ' 물어본 것에 대답이 없으니 돈이 들지 않고 되돌릴 수 있는 쪽으로 한다.' : ''), after: asked ? 60 : (goal.wait ?? 3) })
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
  send({ t: 'continue', text: `[앱 알림] 끝났다고 표시되지 않은 할 일이 있다. 이미 끝난 것은 todo 로 표시하고, 남은 것은 이어서 한다. 남은 것이 없으면 (무시) 만 답한다.\n${list}` })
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
      effort: 'low',
      systemPrompt: SYSTEM_PROMPT,
      tools: ['WebSearch', 'WebFetch'],
      hooks: { ...webHooks, Stop: [finish] },
      mcpServers: { mac: makeMacServer() },
      strictMcpConfig: true,
      allowedTools: ['mcp__mac', 'WebSearch', 'WebFetch'],
      // 헤매다가 끝없이 쓰지 않게 한다.
      maxTurns: 60,
      permissionMode: 'dontAsk',
      settingSources: [],
      persistSession: false,
      env: childEnv(),
      stderr: (line) => console.error(line),
    },
  })
  void read(session)
}

function say(text: string) {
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
        for (const block of m.message.content) {
          if (block.type === 'tool_use') {
            images++
            held = ''
          }
          if (block.type !== 'text') continue
          const text = block.text.replaceAll(IGNORE, '').trim()
          if (!text) continue
          // 조작 직전에 새어 나온 영어 혼잣말일 수 있다. 뒤에 조작이 없을 때만 답으로 본다.
          const korean = text.match(/[가-힣]/g)?.length ?? 0
          const latin = text.match(/[a-z]/gi)?.length ?? 0
          if (korean > latin && !unfinished()) say(text)
          else held = text
        }
      } else if (m.type === 'result') {
        unanswered = 0
        if (held) say(held)
        held = ''
        const answer = closeTurn()
        if (m.subtype === 'error_max_turns') send({ t: 'say', text: '너무 오래 걸려서 여기서 멈췄습니다.' })
        send({ t: 'idle' })
        afterTurn(answer)
        if (renewSoon || images >= MAX_IMAGES) renew()
      }
    }
  } catch (e) {
    if (current !== session) return
    const message = e instanceof Error ? e.message : String(e)
    send({ t: 'error', message, auth: /auth|401|token/i.test(message) })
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

function renew() {
  const old = inbox
  renewSoon = false
  carryOver = pastText()
  asides = []
  open()
  old.close()
}

function onUser(text: string, screen: Screen, fromApp: boolean) {
  send({ t: 'busy' })
  if (!fromApp) heard(text)
  const during = unanswered > 0 && saids.length > 0
  if (during && !fromApp) {
    if (!todos.pending().some((t) => t.state === 'now')) todos.add(saids.join(' / '), 'now')
    todos.add(text, 'new')
  }
  unanswered++
  if (screen.image) images++
  const guides = index()
  // 바뀌었을 때만 다시 알려 준다.
  const known = guides === shownIndex ? '' : `[익힌 사용법 목록]\n${guides || '없음'}\n\n`
  shownIndex = guides
  const [, app = '', window = ''] = screen.text.match(/^이 모니터의 앞쪽 앱: (.*?)(?: \/ 창: (.*))?$/m) ?? []
  const own = notes.forPlace({ app, window, document: '' })
  const lessons = own ? `${own}\n\n` : ''
  const done = asides.length ? `[앱이 바로 처리한 명령. 이미 끝났다]\n${asides.join('\n')}\n\n` : ''
  asides = []
  const todo = todos.text()
  const plan = todo ? `[할 일 목록]\n${todo}\n\n` : ''
  const label = fromApp ? '앱이 보낸 소식' : during ? '하던 일 도중에 들어온 사용자의 말' : '사용자의 말'
  const body = `${carryOver}${done}${known}${lessons}${plan}[지금] ${new Date().toLocaleString('sv-SE')}\n\n[${label}]\n${text}\n\n[현재 화면]\n${screen.text}`
  carryOver = ''
  if (!text.startsWith(KEEP_MARK) && !text.startsWith(REFLECT_MARK)) saids.push(fromApp ? text.split('\n')[0]!.slice(0, 120) : text)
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
open()
listen((m) => {
  switch (m.t) {
    case 'user': return onUser(m.text, m.screen, m.fromApp === true)
    case 'watched': return todos.watched(m.id, m.ok ? 'done' : 'failed')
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
      if (unanswered > 0 && saids.length && !todos.pending().length) todos.add(saids.join(' / '), 'now')
      todos.pauseAll('사용자가 멈춤')
      if (unanswered > 0) session.interrupt().catch((e) => console.error('중단 실패:', e))
  }
})
send({ t: 'ready' })

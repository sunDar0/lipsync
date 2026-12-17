import { query, type Query, type SDKUserMessage } from '@anthropic-ai/claude-agent-sdk'
import { IGNORE, SYSTEM_PROMPT } from './prompt.ts'
import { index } from './guides.ts'
import * as history from './history.ts'
import { macServer, startTurn, whenForgotten } from './tools.ts'
import { webHooks } from './web.ts'
import { listen, send, settle, type Place, type Screen } from './wire.ts'

const MODEL = process.env.VOICE_PILOT_MODEL || 'claude-opus-5-5'
// 화면 이미지가 쌓이면 느려지고 사용량이 늘어, 이만큼 쌓이면 쉬는 틈에 새 세션으로 바꾼다.
const MAX_IMAGES = 40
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

function loadRecent() {
  try {
    history.prune()
    recent = history.all().slice(-MEMORY_TURNS)
  } catch (e) {
    console.error('작업 기록을 읽지 못함:', e)
  }
}

/** 한 명령이 끝났을 때 기록한다. 혼잣말로 보고 넘긴 말은 남기지 않는다. */
function closeTurn() {
  const entry = { at: new Date().toISOString(), said: saids.join(' / '), did: startTurn() }
  const answer = answers.join(' ')
  saids = []
  answers = []
  if (forgetting) {
    forgetting = false
    return
  }
  if (!entry.said || (!entry.did.length && !answer)) return
  recent.push({ ...entry, answer })
  if (recent.length > MEMORY_TURNS) recent.shift()
  try {
    history.add(entry)
  } catch (e) {
    console.error('작업 기록을 저장하지 못함:', e)
  }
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
  session = query({
    prompt: inbox,
    options: {
      model: MODEL,
      effort: 'low',
      systemPrompt: SYSTEM_PROMPT,
      tools: ['WebSearch', 'WebFetch'],
      hooks: webHooks,
      mcpServers: { mac: macServer },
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
      if (m.type === 'assistant') {
        if (m.error) {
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
          if (korean > latin) say(text)
          else held = text
        }
      } else if (m.type === 'result') {
        unanswered = 0
        if (held) say(held)
        held = ''
        closeTurn()
        if (m.subtype === 'error_max_turns') send({ t: 'say', text: '너무 오래 걸려서 여기서 멈췄습니다.' })
        send({ t: 'idle' })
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

function onUser(text: string, screen: Screen) {
  send({ t: 'busy' })
  unanswered++
  if (screen.image) images++
  const guides = index()
  // 바뀌었을 때만 다시 알려 준다.
  const known = guides === shownIndex ? '' : `[익힌 사용법 목록]\n${guides || '없음'}\n\n`
  shownIndex = guides
  const done = asides.length ? `[앱이 바로 처리한 명령. 이미 끝났다]\n${asides.join('\n')}\n\n` : ''
  asides = []
  const body = `${carryOver}${done}${known}[지금] ${new Date().toLocaleString('sv-SE')}\n\n[사용자의 말]\n${text}\n\n[현재 화면]\n${screen.text}`
  carryOver = ''
  saids.push(text)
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
  forgetting = true
  // 이 세션이 아직 기억하고 있으므로 끝나는 대로 새로 시작한다.
  renewSoon = true
})
loadRecent()
carryOver = pastText()
open()
listen((m) => {
  switch (m.t) {
    case 'user': return onUser(m.text, m.screen)
    case 'result': return settle(m)
    case 'note': return onNote(m.said, m.place)
    case 'forget':
      recent = []
      asides = []
      if (unanswered > 0) {
        forgetting = true
        renewSoon = true
      } else renew()
      return
    case 'interrupt':
      if (unanswered > 0) session.interrupt().catch((e) => console.error('중단 실패:', e))
  }
})
send({ t: 'ready' })

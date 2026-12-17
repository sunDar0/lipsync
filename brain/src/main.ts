import { query, type Query, type SDKUserMessage } from '@anthropic-ai/claude-agent-sdk'
import { IGNORE, SYSTEM_PROMPT } from './prompt.ts'
import { macServer } from './tools.ts'
import { listen, send, settle, type Screen } from './wire.ts'

const MODEL = process.env.VOICE_PILOT_MODEL || 'claude-opus-5-5'
// 화면 이미지가 쌓이면 느려지고 사용량이 늘어, 이만큼 쌓이면 쉬는 틈에 새 세션으로 바꾼다.
const MAX_IMAGES = 40
const MEMORY_LINES = 16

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

const recent: string[] = []
function remember(line: string) {
  recent.push(line)
  if (recent.length > MEMORY_LINES) recent.shift()
}

let inbox: Inbox
let session: Query
let images = 0
let unanswered = 0
let carryOver = ''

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
  session = query({
    prompt: inbox,
    options: {
      model: MODEL,
      effort: 'low',
      systemPrompt: SYSTEM_PROMPT,
      tools: [],
      mcpServers: { mac: macServer },
      strictMcpConfig: true,
      allowedTools: ['mcp__mac__act', 'mcp__mac__look'],
      permissionMode: 'dontAsk',
      settingSources: [],
      persistSession: false,
      env: childEnv(),
      stderr: (line) => console.error(line),
    },
  })
  void read(session)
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
          if (block.type === 'tool_use') images++
          if (block.type !== 'text') continue
          const text = block.text.replaceAll(IGNORE, '').trim()
          if (!text) continue
          remember(`비서: ${text}`)
          send({ t: 'say', text })
        }
      } else if (m.type === 'result') {
        unanswered = 0
        send({ t: 'idle' })
        if (images >= MAX_IMAGES) renew()
      }
    }
  } catch (e) {
    if (current !== session) return
    const message = e instanceof Error ? e.message : String(e)
    send({ t: 'error', message, auth: /auth|401|token/i.test(message) })
    send({ t: 'idle' })
    unanswered = 0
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
  carryOver = recent.length ? `[이전 대화 요약]\n${recent.join('\n')}\n\n` : ''
  open()
  old.close()
}

function onUser(text: string, screen: Screen) {
  send({ t: 'busy' })
  unanswered++
  if (screen.image) images++
  const body = `${carryOver}[사용자의 말]\n${text}\n\n[현재 화면]\n${screen.text}`
  carryOver = ''
  remember(`사용자: ${text}`)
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

open()
listen((m) => {
  switch (m.t) {
    case 'user': return onUser(m.text, m.screen)
    case 'result': return settle(m)
    case 'interrupt':
      if (unanswered > 0) session.interrupt().catch((e) => console.error('중단 실패:', e))
  }
})
send({ t: 'ready' })

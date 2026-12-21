import { createSdkMcpServer, query, tool, type SDKUserMessage } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'
import * as notes from './notes.ts'
import { ADVISOR_PROMPT } from './prompt.ts'
import { webHooks } from './web.ts'
import { callApp, send } from './wire.ts'

/**
 * 깊이 생각하는 감독. 조작하는 비서는 빠르게 움직이고, 뜻을 헤아리고 결과를 판정하는 일은 감독이 한다.
 * 코드가 낱말이나 횟수로 가르던 판단을 모두 여기로 옮겼다.
 */
const MODEL = process.env.LIPSYNC_ADVISOR_MODEL || process.env.LIPSYNC_MODEL || 'claude-opus-5-5'
// 감독은 비서보다 얕게 생각하지 않는다.
const DEPTH = ['low', 'medium', 'high', 'xhigh', 'max'] as const
const EFFORT = (process.env.LIPSYNC_ADVISOR_EFFORT || DEPTH[Math.max(DEPTH.indexOf((process.env.LIPSYNC_EFFORT || 'low') as (typeof DEPTH)[number]), 1)]) as (typeof DEPTH)[number]
/** 화면 그림이 쌓이면 느려지므로 이만큼 물으면 새 대화로 바꾼다. */
const MAX_ASKS = Number(process.env.LIPSYNC_ADVISOR_MAX_ASKS) || 12

type Block = { type: 'text'; text: string } | { type: 'image'; source: { type: 'base64'; media_type: 'image/jpeg'; data: string } }

export class Inbox implements AsyncIterable<SDKUserMessage> {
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

let front = ''
/** 지금 앞에 있는 프로그램의 이름. */
export const setFront = (name: string) => void (name && (front = name))

/** 감독은 보고, 조사하고, 노트에 남길 수만 있다. 조작은 하지 못한다. */
const makeEyes = () => createSdkMcpServer({
  name: 'eyes',
  version: '0.1.0',
  alwaysLoad: true,
  tools: [
    tool(
      'look',
      '지금 화면을 본다. region 을 주면 그 부분만 확대해서 본다. 결과를 꼼꼼히 확인할 때 쓴다.',
      {
        display: z.number().int().optional(),
        whole: z.boolean().optional().describe('앞 창만 크게 본 그림을 받고 있을 때, 모니터 전체를 보려면 켠다'),
        region: z.object({ x: z.number(), y: z.number(), width: z.number(), height: z.number() }).optional().describe('마지막으로 받은 화면 그림의 픽셀 기준 영역'),
      },
      async (args) => {
        const r = await callApp('look', args)
        return {
          content: [{ type: 'text' as const, text: r.text }, ...(r.image ? [{ type: 'image' as const, data: r.image, mimeType: 'image/jpeg' }] : [])],
          isError: r.error === true,
        }
      },
    ),
    tool(
      'menus',
      '앞쪽 앱의 메뉴 전체를 열지 않고 읽는다. 이 프로그램에 어떤 기능이 있는지 알아볼 때 쓴다.',
      { query: z.string().optional() },
      async (args) => {
        const r = await callApp('menus', args)
        return { content: [{ type: 'text' as const, text: r.text }], isError: r.error === true }
      },
    ),
    learnTool(),
  ],
})

/** 노트에 적는 도구. 감독과 계획 담당이 함께 쓴다. */
export const learnTool = () =>
    tool(
      'learn',
      '프로그램의 노트에 다음에 더 잘하게 해 줄 것을 적거나 고친다. 그 프로그램이 앞에 나오면 비서에게 자동으로 보인다.',
      {
        app: z.string().min(1).max(60).optional().describe('앞에 있는 프로그램의 노트에 적을 때는 비운다. 다른 프로그램이나 웹 서비스의 노트일 때만 그 이름을 적는다'),
        add: z.array(z.object({ kind: z.enum(notes.KINDS).describe(notes.KIND_HELP), text: z.string().min(2).max(240).describe(notes.TEXT_HELP) })).max(12).default([]),
        remove: z.array(z.number().int()).max(80).default([]).describe('틀렸거나 합친 줄의 번호'),
        fresh: z.boolean().optional().describe('지금 앞에 있지 않은 프로그램의 노트를 처음 만들 때만 켠다'),
        stash: z.object({ title: z.string().min(2).max(80), lines: z.array(z.number().int()).min(1).max(30) }).optional().describe(notes.STASH_HELP),
      },
      async ({ app, add, remove, fresh, stash }) => {
        try {
          // 같은 프로그램의 노트가 이름이 달라 둘로 갈리지 않게, 앞에 있는 프로그램은 앱이 아는 이름으로 적는다.
          const name = app ?? front
          const text = notes.learn(name, add, remove, fresh === true || notes.sameName(name, front), stash)
          send({ t: 'step', text: `배운 것을 적었어요: ${name}` })
          return { content: [{ type: 'text' as const, text }] }
        } catch (e) {
          return { content: [{ type: 'text' as const, text: e instanceof Error ? e.message : String(e) }], isError: true }
        }
      },
    )

/** 감독과의 대화 하나. 답을 기다리는 자리를 대화마다 따로 두어, 닫히는 옛 대화가 새 대화의 물음을 건드리지 못하게 한다. */
interface Talk { inbox: Inbox; asks: number; waiting: ((text: string) => void) | null }

function childEnv(): Record<string, string | undefined> {
  const env: Record<string, string | undefined> = { ...process.env }
  delete env.ANTHROPIC_API_KEY
  delete env.ANTHROPIC_AUTH_TOKEN
  env.CLAUDE_CODE_DISABLE_AUTO_MEMORY = '1'
  env.ENABLE_CLAUDEAI_MCP_SERVERS = 'false'
  return env
}

/** 깊이 생각하는 역할 하나. 저마다 제 대화를 갖고, 한 번에 하나씩만 묻는다. */
export interface RoleOptions {
  /** 비우면 감독과 같은 모델을 쓴다. */
  model?: string
  /** null 이면 생각 깊이를 정하지 않고 모델의 기본값을 쓴다. */
  effort?: (typeof DEPTH)[number] | null
  /** 이만큼 물으면 새 대화로 바꾼다. */
  maxAsks?: number
  /** 웹을 찾아보지 못하게 한다. 글만 보고 바로 답하는 역할에 쓴다. */
  noWeb?: boolean
  /** 대화를 바꿀 때가 되면 다음 물음을 기다리지 않고 미리 새로 연다. 답이 빨라야 하는 역할에 쓴다. */
  eager?: boolean
}

export function role(name: string, systemPrompt: string, servers: () => Record<string, ReturnType<typeof createSdkMcpServer>>, allowed: string[], opts: RoleOptions = {}) {
const maxAsks = opts.maxAsks ?? MAX_ASKS
let talk: Talk | null = null
let line: Promise<unknown> = Promise.resolve()

function open(): Talk {
  const mine: Talk = { inbox: new Inbox(), asks: 0, waiting: null }
  talk = mine
  const session = query({
    prompt: mine.inbox,
    options: {
      model: opts.model ?? MODEL,
      ...(opts.effort === null ? {} : { effort: opts.effort ?? EFFORT }),
      systemPrompt,
      tools: opts.noWeb ? [] : ['WebSearch', 'WebFetch'],
      hooks: opts.noWeb ? {} : webHooks,
      mcpServers: servers(),
      strictMcpConfig: true,
      allowedTools: opts.noWeb ? allowed : [...allowed, 'WebSearch', 'WebFetch'],
      maxTurns: 30,
      permissionMode: 'dontAsk',
      settingSources: [],
      persistSession: false,
      env: childEnv(),
      stderr: (l) => console.error(l),
    },
  })
  void (async () => {
    let said: string[] = []
    try {
      for await (const m of session) {
        if (m.type === 'assistant') {
          if (m.error) console.error(`${name} 오류: ${m.error}`)
          else for (const b of m.message.content) if (b.type === 'text' && b.text.trim()) said.push(b.text.trim())
        } else if (m.type === 'result') {
          // 조사하는 동안 흘린 말이 아니라 마지막에 한 말이 답이다.
          mine.waiting?.(said.at(-1) ?? '')
          mine.waiting = null
          said = []
        }
      }
    } catch (e) {
      console.error(`${name} 오류:`, e)
    }
    if (talk === mine) talk = null
    mine.waiting?.('')
    mine.waiting = null
  })()
  return mine
}

/** 미리 열어 두어 첫 물음이 늦지 않게 한다. */
function warm() {
  if (!talk) open()
}

/** 묻는다. 대답하지 못하면 빈 글을 준다. 한 번에 하나씩만 묻는다. */
function ask(content: Block[], limitSec: number): Promise<string> {
  const run = async () => {
    let mine = talk
    if (!mine || mine.asks >= maxAsks) {
      mine?.inbox.close()
      mine = open()
    }
    mine.asks++
    const here = mine
    const answer = new Promise<string>((resolve) => (here.waiting = resolve))
    here.inbox.push({ type: 'user', parent_tool_use_id: null, message: { role: 'user', content } })
    let timer: NodeJS.Timeout | undefined
    const late = new Promise<string>((resolve) => (timer = setTimeout(() => resolve('\0'), limitSec * 1000)))
    const text = await Promise.race([answer, late])
    clearTimeout(timer)
    if (text !== '\0') {
      if (opts.eager && here.asks >= maxAsks && talk === here) {
        here.inbox.close()
        open()
      }
      return text
    }
    // 늦어진 감독은 버리고 다음에 새로 연다.
    console.error(`${name}이 ${limitSec}초 안에 답하지 못함`)
    here.waiting = null
    if (talk === here) talk = null
    here.inbox.close()
    return ''
  }
  const next = line.then(run, run)
  line = next
  return next
}
return { ask, warm }
}

const advisor = role('감독', ADVISOR_PROMPT, () => ({ eyes: makeEyes() }), ['mcp__eyes'])
export const ask = advisor.ask
export const warm = advisor.warm

/** 지금 화면을 감독에게 보일 꼴로 가져온다. */
export async function screen(): Promise<Block[]> {
  const r = await callApp('look', {})
  return [
    ...(r.image ? [{ type: 'image' as const, source: { type: 'base64' as const, media_type: 'image/jpeg' as const, data: r.image } }] : []),
    { type: 'text' as const, text: `[현재 화면]\n${r.text}` },
  ]
}

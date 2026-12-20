import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { createSdkMcpServer, tool } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'
import { learnTool, role } from './advisor.ts'
import * as notes from './notes.ts'
import { PLANNER_PROMPT } from './prompt.ts'
import { callApp, send } from './wire.ts'

/**
 * 계획 담당. 비서가 손을 움직이는 동안 뒤에서 화면을 보고, 조사하고, 무엇을 어떤 차례로 할지 일지에 정리한다.
 * 계획이 필요한 일인지도 스스로 정한다. 비서는 기다리지 않는다.
 */
export interface Journal {
  /** 지난 것: 무엇을 했고 어떻게 됐는지. */
  done: string[]
  /** 지금 할 것: 맨 위부터 차례대로. */
  now: string[]
  /** 다음에 할 것: 지금은 할 수 없고 언제 다시 할 수 있는지. */
  later: string[]
  /** 비서에게 지금 전할 말. */
  word: string
  /** 계획할 것이 없는 일이다. */
  quiet: boolean
  preparing: boolean
  /** 계획 담당이 다시 보고 싶다고 한 때까지의 초. */
  again: number
}
const empty = (): Journal => ({ done: [], now: [], later: [], word: '', quiet: false, preparing: false, again: 30 })
let journal = empty()
let changed = false
/** 일이 바뀌면 올라간다. 앞 일을 보던 계획이 늦게 도착해 새 일의 일지를 덮지 못하게 한다. */
let epoch = 0
let passEpoch = 0

const folder = join(process.env.LIPSYNC_GUIDES || join(homedir(), 'Library/Application Support/Lipsync/guides'), 'journals')
const file = (app: string) => join(folder, `${app.normalize('NFC').toLowerCase().replace(/[^\p{L}\p{N}]/gu, '') || 'unknown'}.json`)

/** 새 일을 시작한다. keep 은 여러 날에 걸쳐 이어지는 일이라 지난 일지를 이어 쓴다. */
export function start(app: string, keep: boolean) {
  journal = empty()
  epoch++
  pendingSince = Date.now()
  if (!keep) return
  try {
    const saved = JSON.parse(readFileSync(file(app), 'utf8')) as Partial<Journal> & { at?: string }
    // 지난번의 '지금 할 것'은 그때의 화면에서 나온 것이다. 지난 것과 다음에 할 것만 이어받고 새로 정리하게 한다.
    journal.done = [...(saved.done ?? []), ...(saved.now?.length ? [`(${saved.at ?? '지난번'}에 하려다 남긴 것) ${saved.now.join(', ')}`.slice(0, 400)] : [])].slice(-12)
    journal.later = saved.later ?? []
  } catch {}
}

function save(app: string) {
  try {
    mkdirSync(folder, { recursive: true })
    writeFileSync(file(app), JSON.stringify({ at: new Date().toLocaleString('sv-SE'), done: journal.done, now: journal.now, later: journal.later }, null, 1))
  } catch (e) {
    console.error('일지를 저장하지 못함:', e)
  }
}

const list = (items: string[]) => items.map((a, i) => `${i + 1}. ${a}`).join('\n')

/** 일지 전체. 계획 담당과 감독이 본다. */
export const whole = () => [
  journal.done.length && `지난 것:\n${list(journal.done)}`,
  journal.now.length && `지금 할 것:\n${list(journal.now)}`,
  journal.later.length && `다음에 할 것:\n${list(journal.later)}`,
].filter(Boolean).join('\n')

/** 이 일에서 계획 담당이 아직 한 번도 계획을 내지 않았는지. */
let pendingSince = 0
const pending = () => pendingSince > 0 && Date.now() - pendingSince < 60_000
let asked = 0
/** 첫 계획이 아직 없는 채로 제때 누르는 일을 시작하려 할 때, 이 일에서 한 번만 참이다. 시작하기 전에 한 번 더 따져 보게 하는 데 쓴다. */
export const firstRun = () => {
  if (!pending() || asked === epoch) return false
  asked = epoch
  return true
}

/** 비서에게 조작할 때마다 보이는 것. */
export const forOperator = () => pending()
  ? '[계획 담당이 이 일의 첫 계획을 아직 내지 않았다. 곧 온다. 그때까지 열고 보고 읽는 것은 하되, 값을 치르거나 되돌릴 수 없거나 정해진 기회를 쓰는 조작은 계획이 온 뒤에 한다]'
  : journal.now.length || journal.word || journal.preparing ? [
  '[계획 담당이 정리한 것. 화면을 본 것은 당신이니, 화면과 어긋나면 화면을 믿고 seen 에 적는다]',
  journal.preparing && '계획 담당이 아직 준비 중이다. 본 작업은 준비가 끝난 뒤에 시작한다. 지금은 아래에 적힌 것만 한다.',
  journal.now.length && `지금 할 것(맨 위부터):\n${list(journal.now)}`,
  journal.later.length && `다음에 할 것: ${journal.later.join(' / ')}`,
  journal.word && `계획 담당의 말: ${journal.word}`,
].filter(Boolean).join('\n') : ''

export const isQuiet = () => journal.quiet
export const againSec = () => journal.again

const makeDesk = (app: () => string, keep: () => boolean) => createSdkMcpServer({
  name: 'desk',
  version: '0.1.0',
  alwaysLoad: true,
  tools: [
    tool(
      'peek',
      '지금 화면을 본다. 비서의 조작을 방해하지 않는다. region 을 주면 그 부분만 확대해서 본다.',
      { region: z.object({ x: z.number(), y: z.number(), width: z.number(), height: z.number() }).optional().describe('모니터 전체 그림의 픽셀 기준 영역') },
      async (args) => {
        const r = await callApp('peek', args)
        return {
          content: [{ type: 'text' as const, text: r.text }, ...(r.image ? [{ type: 'image' as const, data: r.image, mimeType: 'image/jpeg' }] : [])],
          isError: r.error === true,
        }
      },
    ),
    learnTool(),
    tool(
      'read_note',
      '프로그램의 노트를 읽는다. 앞에 있는 프로그램의 노트는 이미 적혀 온다. 이 일에 쓸 다른 프로그램의 것을 볼 때 쓴다.',
      { app: z.string().min(1).max(60) },
      async ({ app }) => ({ content: [{ type: 'text' as const, text: notes.read(app) || `'${app}' 노트는 없다.` }] }),
    ),
    tool(
      'plan',
      '일지를 고쳐 적는다. 적은 것이 비서에게 조작할 때마다 보인다. 한 번 볼 때마다 한 번 부른다.',
      {
        quiet: z.boolean().optional().describe('한두 걸음이면 끝나는 일이라 계획할 것이 없으면 켠다. 켜면 이 일에서는 다시 부르지 않는다'),
        done: z.array(z.string().max(160)).max(12).default([]).describe('지난 것. 끝낸 일과 그 결과를 짧게. 오래된 것은 합쳐 줄인다'),
        now: z.array(z.string().max(120)).max(15).default([]).describe('지금 할 것. 맨 위가 가장 먼저 할 일. 무엇을 하는지만 적고 어디를 누르는지는 적지 않는다. 모르는 곳은 "알아보기: ..."로 적는다'),
        later: z.array(z.string().max(140)).max(12).default([]).describe('다음에 할 것. 지금은 할 수 없는 일과, 언제 다시 할 수 있는지'),
        preparing: z.boolean().optional().describe('본 작업에 들어가기 전의 준비(조사와 배우기)가 아직 끝나지 않았으면 켠다. 켜져 있는 동안 비서는 본 작업을 시작하지 않는다. 준비가 끝나면 끈다'),
        word: z.string().max(240).optional().describe('비서에게 지금 전할 말이 있을 때만. 잘못 가고 있는 것, 조사 결과를 기다려야 하는 것'),
        again_sec: z.number().min(5).max(600).optional().describe('몇 초 뒤에 다시 볼지. 비서가 빠르게 여러 일을 지나는 중이면 짧게, 오래 걸리는 한 가지를 하는 중이면 길게'),
      },
      async ({ quiet, preparing, done, now, later, word, again_sec }) => {
        if (passEpoch !== epoch) return { content: [{ type: 'text' as const, text: '그 사이 일이 바뀌었다. 적지 않았다.' }] }
        // 계속하는 일은 도중에 들어온 짧은 말 때문에 계획을 그만두지 않는다. 그만두면 처음 목표가 계획 없이 돈다.
        if (quiet === true && keep()) {
          return { content: [{ type: 'text' as const, text: '계속하는 일이라 계획을 그만둘 수 없다. 도중에 들어온 말은 계획에 반영하고, 사용자가 처음 시킨 목표를 위한 계획을 이어서 plan 으로 적는다.' }], isError: true }
        }
        pendingSince = 0
        journal = { done, now, later, word: word ?? '', quiet: quiet === true, preparing: preparing === true && quiet !== true, again: again_sec ?? 30 }
        changed = true
        console.error(`계획 담당: ${journal.quiet ? '계획할 것 없음' : `${journal.preparing ? '준비 중, ' : ''}지금 ${now.length}가지, 다음 ${later.length}가지, ${journal.again}초 뒤 다시${word ? `, 말: ${word}` : ''}\n${list(now)}`}`)
        if (keep() && !journal.quiet) save(app())
        if (now.length) send({ t: 'step', text: `계획: ${now[0]}` })
        return { content: [{ type: 'text' as const, text: '적었다.' }] }
      },
    ),
  ],
})

type Block = { type: 'text'; text: string } | { type: 'image'; source: { type: 'base64'; media_type: 'image/jpeg'; data: string } }
let me: ReturnType<typeof role> | null = null

/** 한 번 살핀다. 일지가 고쳐졌으면 true. */
export async function pass(facts: string, app: () => string, keep: () => boolean): Promise<boolean> {
  me ??= role('계획 담당', PLANNER_PROMPT, () => ({ desk: makeDesk(app, keep) }), ['mcp__desk'])
  changed = false
  passEpoch = epoch
  const r = await callApp('peek', {})
  const content: Block[] = [
    ...(r.image ? [{ type: 'image' as const, source: { type: 'base64' as const, media_type: 'image/jpeg' as const, data: r.image } }] : []),
    { type: 'text' as const, text: `[현재 화면] ${r.text}\n\n${facts}\n\n[지금 일지]\n${whole() || '(아직 없음)'}` },
  ]
  try {
    await me.ask(content, 240)
  } finally {
    // 계획을 냈든 낼 것이 없다고 했든, 한 번 돌았으면 더 기다리게 하지 않는다.
    if (passEpoch === epoch) pendingSince = 0
  }
  return changed
}

export const warm = (app: () => string, keep: () => boolean) => {
  me ??= role('계획 담당', PLANNER_PROMPT, () => ({ desk: makeDesk(app, keep) }), ['mcp__desk'])
  me.warm()
}

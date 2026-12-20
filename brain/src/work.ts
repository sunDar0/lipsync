import * as outgoing from './outgoing.ts'
import type { HookCallbackMatcher } from '@anthropic-ai/claude-agent-sdk'
import * as advisor from './advisor.ts'
import * as notes from './notes.ts'
import * as planner from './planner.ts'
import * as todos from './todos.ts'
import { send } from './wire.ts'

/**
 * 한 번의 일에서 있었던 사실을 모아 두었다가, 비서가 끝내려 할 때 감독에게 보여 판정을 받는다.
 * 여기서는 아무것도 판단하지 않는다. 사실을 모으고, 감독의 말을 전할 뿐이다.
 */
/** 감독이 되돌려 보낼 수 있는 횟수. 끝없이 되풀이해 사용량을 쓰지 않게 하는 한도다. */
const MAX_RETURNS = Number(process.env.LIPSYNC_MAX_RETURNS) || 6
/** 계속하는 일은 차례마다 묻지 않고 이만큼에 한 번 살핀다. */
const KEEP_EVERY = Number(process.env.LIPSYNC_KEEP_EVERY) || 1

let said = ''
let app = ''
let log: string[] = []
let acts = 0
let unjudged = 0
let returns = 0
let keepRounds = 0
let repeating = false
let onReturn: () => void = () => {}
let stuck = ''
let seen: string[] = []
let planning = false
let passing = false
let again = false
let planTimer: NodeJS.Timeout | undefined
/** 조작할 때마다 비서에게 보이는 계획. */
export const lastSaid = () => said
/** 이번 차례가 사용자의 말 없이 앱이 시킨 것인지. */
export const isRepeat = () => repeating
export const planText = () => planner.forOperator()
export const firstRun = () => planner.firstRun()
/** 비서가 계획에 없는 할 것을 화면에서 보았다. 계획 담당에게 넘긴다. */
export function sawMore(items: string[]) {
  seen = [...seen, ...items].slice(-20)
  wakePlanner()
}
/** 계획 담당을 깨운다. 살피는 중이면 끝난 뒤 한 번 더 살피게 한다. 다시 볼 때는 계획 담당이 스스로 정한다. */
function wakePlanner() {
  if (!planning || planner.isQuiet()) return
  clearTimeout(planTimer)
  if (passing) return void (again = true)
  passing = true
  const fresh = seen
  seen = []
  const more = fresh.length ? `\n\n비서가 화면에서 새로 본 것:\n${fresh.map((s) => `- ${s}`).join('\n')}` : ''
  planner.pass(`[계획]\n${facts()}${more}`, () => app, () => !!todos.keeping()).catch((e) => console.error('계획 담당 오류:', e)).then(() => {
    passing = false
    if (!planning || planner.isQuiet()) return
    if (again) {
      again = false
      wakePlanner()
    } else planTimer = setTimeout(wakePlanner, planner.againSec() * 1000)
  })
}
/** 계속하는 일이 시작됐다. 지난 일지를 이어받는다. */
export function keepStarted() {
  planner.start(app, true)
  planning = true
  wakePlanner()
}
/** 차례가 끝났다. 계획 담당도 쉰다. */
export function rest() {
  planning = false
  clearTimeout(planTimer)
}
/** 비서가 막혔다고 적었다. 이번 차례는 감독이 반드시 본다. */
export const gotStuck = (what: string) => void (stuck = what)
let fixed = ''
/** 감독이 통과시키며 바로잡아 준 답. 한 번 가져가면 지운다. */
export function fixedAnswer(): string {
  const text = fixed
  fixed = ''
  return text
}
let unseen = false
/** 감독이 결과를 보지 못한 채 끝났는지. 한 번 묻고 나면 지운다. */
export function wentUnseen(): boolean {
  const was = unseen
  unseen = false
  return was
}

/** 감독이 되돌려 보냈을 때 부를 일. */
/** 지금 하는 일을 시킨 말. */
export const saidText = () => said

export const whenReturned = (f: () => void) => void (onReturn = f)

/** 새 말이 들어왔다. repeating 은 앱이 시킨 계속하는 일의 다음 차례. */
export function begin(text: string, front: string, isRepeat: boolean) {
  said = text
  if (!isRepeat) outgoing.during(text)
  if (front) app = front
  advisor.setFront(app)
  repeating = isRepeat
  if (!isRepeat && !todos.keeping()) planner.start(app, false)
  // 계속하는 일의 차례는 시작부터, 그 밖의 일은 손을 대기 시작할 때부터 계획 담당이 함께 본다.
  planning = !!todos.keeping()
  if (planning) wakePlanner()
  if (isRepeat) keepRounds++
}

export function reset() {
  log = []
  stuck = ''
  acts = unjudged = returns = 0
}

export function setFront(name: string) {
  if (!name) return
  app = name
  advisor.setFront(name)
}
export const front = () => app

/** 있었던 일을 적는다. 감독이 무엇을 했는지 알 수 있게 한다. */
export function record(line: string) {
  log.push(line.replace(/\s+/g, ' ').slice(0, 300))
  if (log.length > 60) log.splice(0, log.length - 60)
}

export function didAct() {
  acts++
  if (!planning) {
    planning = true
    wakePlanner()
  }
  unjudged++
}

/** 이번 일에서 화면을 조작했는지. 조작했으면 감독이 본 뒤에 답을 내보낸다. */
export const acted = () => acts > 0

function facts(answer?: string): string {
  const list = todos.text()
  const keeping = todos.keeping()
  const note = notes.read(app)
  return [
    `지금: ${new Date().toLocaleString('sv-SE')}`,
    keeping && `사용자가 처음 시킨 일(이 일의 목표다. 도중에 들어온 말이 이 목표를 이루는 데 필요한 것인지, 목표를 바꾸는 것인지는 판단한다): ${keeping.asked || keeping.what}`,
    `${keeping ? '가장 최근에 들어온 말' : said.includes(' / ') ? '사용자의 말(맨 앞이 처음 시킨 일이고, 뒤의 것은 그 일을 하는 도중에 덧붙인 말이다)' : '사용자의 말'}: ${said || '(없음)'}`,
    list && `할 일 목록:\n${list}`,
    keeping && `계속하는 일은 차례로 나누어 한다. 비서가 이번 차례를 마치면 앱이 ${keeping.wait ?? 3}초 뒤에 다음 차례를 저절로 시킨다. 차례를 마치는 것은 그만두는 것이 아니다.`,
    `앞에 있는 프로그램: ${app || '모름'}`,
    note && `이 프로그램의 노트:\n${note}`,
    `노트가 있는 프로그램: ${notes.names().join(', ') || '없음'}`,
    `비서가 이번에 한 일:\n${log.length ? log.map((l, i) => `${i + 1}. ${l}`).join('\n') : '아직 없음'}`,
    planner.whole() && `계획 담당의 일지:\n${planner.whole()}`,
    answer !== undefined && `비서가 하려는 답: ${answer || '(말없이 끝내려 함)'}`,
  ].filter(Boolean).join('\n\n')
}

/** 비서가 도움을 청했다. 감독이 화면을 보고 뜻을 헤아려 방법을 알려 준다. */
export async function consult(question: string, tried: { how: string; short: string }[] = []): Promise<string> {
  send({ t: 'step', text: '깊이 생각하는 중' })
  for (const t of tried) record(`해 본 것: ${t.how} ⇒ 모자란 정도: ${t.short}`)
  const stuck = tried.length ? '\n\n비서는 막혀 있다. 위에 적힌 해 본 것과 모자란 정도를 보고 판정한다.' : ''
  const text = await advisor.ask([...(await advisor.screen()), { type: 'text', text: `[상담]\n${facts()}\n\n비서의 물음: ${question}${stuck}` }], 240)
  record(`감독에게 물음: ${question} → ${text ? '답을 받음' : '답이 없음'}`)
  return text ? `${text}\n\n(감독이 화면을 다시 보았다. 요소 번호가 바뀌었을 수 있으니 조작하기 전에 look 으로 다시 본다.)` : '감독이 답하지 못했다. 스스로 판단해서 한다.'
}

/** 비서가 조작 한도에 닿아 답을 내지 못하고 끊겼다. 감독이 화면과 한 일을 보고 사용자에게 할 말을 정리한다. */
export async function wrapUp(): Promise<string> {
  send({ t: 'step', text: '어디까지 했는지 정리하는 중' })
  const text = await advisor.ask([...(await advisor.screen()), { type: 'text', text: `[마무리]\n${facts()}` }], 90)
  return (/^답:\s*([\s\S]+)$/m.exec(text)?.[1] ?? text).trim()
}

/** 계속하는 일을 시작할 때, 이 일을 잘한다는 것이 무엇인지 감독이 정한다. */
export async function aim(what: string): Promise<string> {
  send({ t: 'step', text: '무엇을 이루면 잘하는 것인지 정하는 중' })
  const text = await advisor.ask([...(await advisor.screen()), { type: 'text', text: `[기준]\n${facts()}\n\n비서가 시작하려는 계속하는 일: ${what}` }], 240)
  record(`감독이 기준을 정함: ${text ? text.slice(0, 200) : '답이 없음'}`)
  return text.slice(0, 900)
}

/** 예, 아니오로 답할 수 있는 뜻풀이를 감독에게 묻는다. 답을 받지 못하면 undefined. */
export async function yesNo(question: string): Promise<boolean | undefined> {
  // 답을 받지 못했으면 한 번 더 묻는다.
  for (let tries = 0; tries < 2; tries++) {
    const text = await advisor.ask([{ type: 'text', text: `[뜻풀이]\n${facts()}\n\n${question}\n첫 줄에 예 또는 아니오만 쓰고, 다음 줄에 까닭을 한 문장으로 쓴다.` }], 60)
    if (/^\s*예/.test(text)) return true
    if (/^\s*아니/.test(text)) return false
    console.error(`감독이 뜻풀이에 답하지 못함(${tries + 1}번째): ${text.slice(0, 80) || '(없음)'}`)
  }
  return undefined
}

/** 승인을 기다리는 중에 들린 말이 승인인지 감독이 정한다. 분명하지 않으면 null. */
export async function approval(what: string, heard: string): Promise<boolean | null> {
  const text = await advisor.ask([{ type: 'text', text: `[승인]\n앱이 사용자에게 이 동작을 해도 되는지 물었다: ${what}\n그 뒤 마이크로 들린 말: ${heard}\n\n${facts()}` }], 30)
  console.error(`감독의 승인 판단: ${text.slice(0, 200) || '(없음)'}`)
  if (/^\s*승인/.test(text)) return true
  if (/^\s*거절/.test(text)) return false
  return null
}

/** 일정으로 시작한 일에서, 하려는 동작이 사용자가 일정을 걸 때 미리 허락한 범위 안인지 감독이 정한다. */
export async function permitted(what: string, allowed: string): Promise<boolean> {
  const text = await advisor.ask([{ type: 'text', text: `[미리 허락]\n사용자가 일정을 걸 때 미리 허락한 범위: ${allowed}\n비서가 지금 하려는 동작: ${what}` }], 45)
  console.error(`감독의 미리 허락 판단: ${text.slice(0, 200) || '(없음)'}`)
  return /^\s*승인/.test(text)
}

/** 끝내려 할 때 감독의 판정을 받는다. 판정할 것이 없거나 한도를 넘겼으면 그대로 끝낸다. */
export const finish: HookCallbackMatcher = {
  hooks: [
    async (input) => {
      if (input.hook_event_name !== 'Stop' || !unjudged || returns >= MAX_RETURNS) return {}
      // 계속하는 일은 가끔만 살피지만, 막혔다고 적은 차례는 반드시 살핀다.
      if (repeating && keepRounds % KEEP_EVERY && !stuck) {
        unjudged = 0
        return {}
      }
      unjudged = 0
      stuck = ''
      send({ t: 'step', text: '결과를 살펴보는 중' })
      let verdict = ''
      try {
        verdict = await advisor.ask([...(await advisor.screen()), { type: 'text', text: `[판정]\n${facts(input.last_assistant_message ?? '')}` }], 150)
      } catch (e) {
        console.error('판정을 받지 못함:', e)
      }
      console.error(`감독의 판정: ${verdict.slice(0, 400) || '(없음)'}`)
      // 판정을 받지 못했으면 그대로 끝내되, 확인하지 못했다는 사실을 답에 붙인다.
      if (!verdict.trim()) unseen = true
      if (!/^\s*되돌림/.test(verdict)) {
        // 통과시키면서 답의 말을 바로잡아 주었으면 그 답을 내보낸다.
        fixed = /^답:\s*([\s\S]+)$/m.exec(verdict)?.[1]?.trim() ?? ''
        return {}
      }
      returns++
      onReturn()
      const reason = verdict.replace(/^\s*되돌림\s*/, '').trim()
      record(`감독이 되돌려 보냄: ${reason}`)
      return { decision: 'block' as const, reason: `[감독의 판정] 아직 끝나지 않았다. ${reason}\n\n감독이 화면을 다시 보았으니 look 으로 화면을 새로 본 뒤 이어서 한다. 방금 하려던 답은 사용자에게 전해지지 않았다.` }
    },
  ],
}

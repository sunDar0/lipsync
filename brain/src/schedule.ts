import { mkdirSync, readFileSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { send } from './wire.ts'

/**
 * 정해진 때에 시작할 일. 파일에 남아 앱을 껐다 켜도 이어진다.
 * 때가 되면 앱에 알리기만 한다. 사용자가 맥을 쓰는 중일 때 언제 시작할지는 앱이 단계에 따라 정한다.
 */
export type Level = 'exact' | 'urgent' | 'normal' | 'idle'
export type Repeat = 'none' | 'daily' | 'weekdays' | 'weekly'
export interface Entry {
  id: number
  what: string
  /** 다음에 시작할 때. */
  at: number
  repeat: Repeat
  level: Level
  /** 일정을 걸 때 사용자가 미리 허락한, 되돌릴 수 없는 동작의 범위. */
  allowed: string
  made: number
}

export const LEVELS: Record<Level, string> = {
  exact: '정각에(쓰는 중이어도 그 시각에 시작)',
  urgent: '급함(쓰는 중이면 알리고 묻기)',
  normal: '보통(쓰는 중이면 알리고 손 뗄 때까지 기다리기)',
  idle: '한가할 때(알리지 않고 자리가 빌 때)',
}
const REPEATS: Record<Repeat, string> = { none: '한 번', daily: '매일', weekdays: '평일마다', weekly: '매주' }

const folder = process.env.MOONWALK_GUIDES || join(homedir(), 'Library/Application Support/Moonwalk/guides')
const file = join(folder, 'schedule.json')
/** 이만큼 넘게 늦었으면 때를 놓친 것으로 본다. */
const LATE_MS = 5 * 60 * 1000

let items: Entry[] = []
let lastId = 0
/** 앱에 알린 뒤 아직 시작하지 않은 것. 같은 것을 두 번 알리지 않는다. */
const told = new Set<number>()

function load() {
  try {
    items = JSON.parse(readFileSync(file, 'utf8')) as Entry[]
    lastId = Math.max(0, ...items.map((e) => e.id))
  } catch {
    items = []
  }
}

function save() {
  try {
    mkdirSync(folder, { recursive: true })
    writeFileSync(file, JSON.stringify(items, null, 1))
  } catch (e) {
    console.error('일정을 저장하지 못함:', e)
  }
  const next = items.length ? Math.min(...items.map((e) => e.at)) : null
  send({ t: 'schedule', next: next === null ? null : next / 1000, count: items.length })
}

const stamp = (ms: number) => new Date(ms).toLocaleString('sv-SE').slice(0, 16)

/** "HH:MM" 이면 오늘 그 시각(이미 지났으면 내일), "YYYY-MM-DD HH:MM" 이면 그때. */
export function parseAt(at: string, now = Date.now()): number {
  const day = /^(\d{4})-(\d{2})-(\d{2})[ T](\d{1,2}):(\d{2})$/.exec(at.trim())
  if (day) return new Date(+day[1]!, +day[2]! - 1, +day[3]!, +day[4]!, +day[5]!).getTime()
  const time = /^(\d{1,2}):(\d{2})$/.exec(at.trim())
  if (!time) throw new Error('at 은 "HH:MM" 이나 "YYYY-MM-DD HH:MM" 으로 적는다.')
  const d = new Date(now)
  d.setHours(+time[1]!, +time[2]!, 0, 0)
  if (d.getTime() <= now) d.setDate(d.getDate() + 1)
  return d.getTime()
}

/** 되풀이하는 일정의 다음 때. 지금보다 뒤가 될 때까지 넘긴다. */
function following(e: Entry, now: number): number {
  const d = new Date(e.at)
  do {
    d.setDate(d.getDate() + (e.repeat === 'weekly' ? 7 : 1))
  } while (d.getTime() <= now || (e.repeat === 'weekdays' && [0, 6].includes(d.getDay())))
  return d.getTime()
}

export function add(what: string, at: number, repeat: Repeat, level: Level, allowed: string): Entry {
  const e: Entry = { id: ++lastId, what: what.slice(0, 300), at, repeat, level, allowed: allowed.slice(0, 300), made: Date.now() }
  items.push(e)
  save()
  return e
}

export function find(id: number): Entry {
  const e = items.find((i) => i.id === id)
  if (!e) throw new Error(`일정 ${id} 이(가) 없다.`)
  return e
}

export function remove(id: number): Entry {
  const e = find(id)
  items = items.filter((i) => i.id !== id)
  told.delete(id)
  send({ t: 'undue', id })
  save()
  return e
}

/** 이번 한 번만 건너뛴다. 되풀이하지 않는 일정이면 없어진다. */
export function skip(id: number): Entry | null {
  const e = find(id)
  if (e.repeat === 'none') {
    remove(id)
    return null
  }
  e.at = following(e, Math.max(Date.now(), e.at))
  told.delete(id)
  send({ t: 'undue', id })
  save()
  return e
}

export function change(id: number, patch: Partial<Pick<Entry, 'what' | 'at' | 'repeat' | 'level' | 'allowed'>>): Entry {
  const e = find(id)
  Object.assign(e, patch)
  if (patch.at !== undefined) {
    told.delete(id)
    send({ t: 'undue', id })
  }
  save()
  return e
}

/** 지금 바로 시작하게 한다. 사용자가 기다리던 일정을 지금 하라고 했을 때. */
export function now(id: number) {
  tell(find(id), true)
}

export const line = (e: Entry) =>
  `[${e.id}] ${stamp(e.at)} ${REPEATS[e.repeat]} / ${LEVELS[e.level]} / ${e.what}${e.allowed ? ` / 미리 허락: ${e.allowed}` : ''}`

export const text = () => [...items].sort((a, b) => a.at - b.at).map(line).join('\n')

function tell(e: Entry, force = false) {
  const late = Math.max(0, Math.round((Date.now() - e.at) / 1000))
  told.add(e.id)
  const scope = e.allowed
    ? `일정을 걸 때 사용자가 미리 허락한 범위: ${e.allowed}\n이 범위 안의 되돌릴 수 없는 동작도 risky 에 그대로 적는다. 범위 안인지는 감독이 확인하고, 안이면 묻지 않고 실행된다. 범위 밖이면 사용자에게 승인을 묻게 되고, 자리에 없으면 그 동작은 하지 않고 남긴다.`
    : '미리 허락받은 것이 없다. 되돌릴 수 없는 동작은 승인을 받는다.'
  const text = `[일정] 사용자가 ${stamp(e.at)} 에 하라고 걸어 둔 일: ${e.what}\n${LEVELS[e.level]}${late > 60 ? ` ${Math.round(late / 60)}분 늦게 시작한다.` : ''}\n${scope}\n사용자가 자리에 없을 수 있다. 사용자가 쓰던 창과 적던 글은 건드리지 않고, 끝나면 무엇을 했는지 짧게 답한다.`
  send({ t: 'due', id: e.id, text, what: e.what, level: e.level, allowed: e.allowed, late, force })
}

/** 앱이 시작했다고 알려 오면 다음 때로 넘기거나 지운다. */
export function started(id: number) {
  const e = items.find((i) => i.id === id)
  told.delete(id)
  if (!e) return
  if (e.repeat === 'none') items = items.filter((i) => i.id !== id)
  else e.at = following(e, Date.now())
  save()
}

function check() {
  const t = Date.now()
  let changed = false
  for (const e of items) {
    if (e.at > t || told.has(e.id)) continue
    // 자리가 빌 때 하면 되는 되풀이 일은 때를 놓쳤으면 이번 것을 건너뛴다.
    if (e.level === 'idle' && e.repeat !== 'none' && t - e.at > LATE_MS) {
      console.error(`일정 ${e.id} 건너뜀(때를 놓침): ${e.what}`)
      e.at = following(e, t)
      changed = true
      continue
    }
    tell(e)
  }
  if (changed) save()
}

export function start() {
  load()
  save()
  check()
  // 맥이 잠들었다 깨어나도 놓치지 않게, 긴 타이머 하나 대신 짧게 자주 본다.
  setInterval(check, 3000).unref()
}

import { send } from './wire.ts'

/** 여러 일이 겹쳤을 때 하나도 빠뜨리지 않도록 적어 두는 목록. 일이 하나뿐이면 만들지 않는다. */
export type State = 'new' | 'now' | 'later' | 'watch' | 'keep' | 'paused' | 'done' | 'failed' | 'cancelled'
export interface Todo {
  id: number
  what: string
  state: State
  note: string
  at: number
  /** watch 상태일 때 앱이 붙인 번호. */
  watch?: number
  /** keep 상태일 때 다음 차례까지 쉴 시간(초). */
  wait?: number
  /** keep 의 목표를 정한 사용자의 말. 글자 그대로 둔다. 목표를 바꾼 말이 있으면 뒤에 잇는다. */
  asked?: string
  /** 계속하는 동안 사용자가 덧붙인 지시. 대화가 새로 시작돼도 남는다. */
  orders?: string[]
  /** keep 상태일 때 감독이 정한, 이 일을 잘한다는 기준. */
  aim?: string
  /** keep 상태일 때 사용자가 정한 끝나는 때. */
  until?: number
}

const NAMES: Record<State, string> = {
  new: '방금 들어옴', now: '하는 중', later: '차례를 기다림', watch: '끝나기를 기다리는 중',
  keep: '멈출 때까지 계속하는 중', paused: '멈춤', done: '완료', failed: '실패', cancelled: '취소',
}
const KEEP_MS = 2 * 60 * 60 * 1000
const MAX = 30

let items: Todo[] = []
let lastId = 0

const open = (t: Todo) => t.state === 'new' || t.state === 'now' || t.state === 'later'
const alive = (t: Todo) => open(t) || t.state === 'watch' || t.state === 'keep'

function changed() {
  const now = Date.now()
  items = items.filter((t) => alive(t) || now - t.at < KEEP_MS).slice(-MAX)
  send({ t: 'todos', items: items.filter(alive).map(({ what, state, note }) => ({ what, state, note: state === 'keep' ? note : '' })) })
}

export function add(what: string, state: State, extra: Partial<Todo> = {}): Todo {
  const t: Todo = { id: ++lastId, what: what.slice(0, 200), state, note: '', at: Date.now(), ...extra }
  items.push(t)
  changed()
  return t
}

export function set(id: number, patch: Partial<Pick<Todo, 'what' | 'asked' | 'state' | 'note' | 'watch' | 'wait' | 'orders' | 'until'>>): Todo {
  const t = items.find((i) => i.id === id)
  if (!t) throw new Error(`할 일 ${id} 이(가) 없다.`)
  Object.assign(t, patch, { at: Date.now() })
  changed()
  return t
}

export const pending = () => items.filter(open)
export const keeping = () => items.find((t) => t.state === 'keep')

/** 계속하는 일에 마감이 있으면 지금 얼마나 남았는지. 조작 결과에 붙여 비서가 때를 알게 한다. */
export function deadline(): string {
  const t = keeping()
  if (!t?.until) return ''
  const left = Math.round((t.until - Date.now()) / 1000)
  if (left <= 0) return '[마감 지남] 사용자가 정한 시간이 다 됐다. 새로 벌이지 말고 지금 하던 것만 마무리한 뒤(저장할 것은 저장) 결과를 알리고 끝낸다.'
  return `[마감] ${left >= 90 ? `${Math.round(left / 60)}분` : `${left}초`} 남음`
}

export function watched(watch: number | null, state: State) {
  for (const t of items) if (t.state === 'watch' && (watch === null || t.watch === watch)) Object.assign(t, { state, at: Date.now() })
  changed()
}

export function pauseAll(note: string) {
  for (const t of items) if (open(t) || t.state === 'keep') Object.assign(t, { state: 'paused', note: t.note || note, at: Date.now() })
  changed()
}

export function forgetFinished() {
  items = items.filter(alive)
  changed()
}

export function text(list = items): string {
  return list.map((t) => `[${t.id}] ${NAMES[t.state]}: ${t.what}${t.until ? ` (마감 ${new Date(t.until).toLocaleTimeString('sv-SE').slice(0, 5)})` : ''}${t.note ? ` (${t.note})` : ''}${t.asked ? `\n    목표를 정한 사용자의 말: ${t.asked}` : ''}${t.orders?.length ? `\n    목표를 이루는 데 필요하다고 본, 도중에 덧붙인 지시: ${t.orders.join(' / ')}` : ''}${t.aim ? `\n    잘한다는 기준(감독이 정함): ${t.aim}` : ''}`).join('\n')
}

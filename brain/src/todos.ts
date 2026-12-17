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
  /** 계속하는 동안 사용자가 덧붙인 지시. 대화가 새로 시작돼도 남는다. */
  orders?: string[]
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

export function set(id: number, patch: Partial<Pick<Todo, 'what' | 'state' | 'note' | 'watch' | 'wait' | 'orders'>>): Todo {
  const t = items.find((i) => i.id === id)
  if (!t) throw new Error(`할 일 ${id} 이(가) 없다.`)
  Object.assign(t, patch, { at: Date.now() })
  changed()
  return t
}

/**
 * 계속하는 일을 끝내도 되는 말인지. "이 모드는 여기까지만 하고 다른 거 해"는 하는 방법을 바꾸라는 말이지 그만두라는 말이 아니다.
 */
export function endsKeeping(said: string): boolean {
  const s = said.replace(/\s+/g, '')
  if (/(다른|다음|말고|바꿔|바꾸|대신|이번만|이번판|이모드|이것만|이거만|까지만)/.test(s)) return false
  return /(그만|멈춰|멈추|중지|중단|정지|종료|끝내|꺼줘|꺼|스톱|하지마|안해도)/.test(s)
}

export const pending = () => items.filter(open)
export const keeping = () => items.find((t) => t.state === 'keep')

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
  return list.map((t) => `[${t.id}] ${NAMES[t.state]}: ${t.what}${t.note ? ` (${t.note})` : ''}${t.orders?.length ? `\n    사용자가 덧붙인 지시: ${t.orders.join(' / ')}` : ''}`).join('\n')
}

import { role } from './advisor.ts'
import { HEED, IGNORE, LISTENER_PROMPT } from './prompt.ts'

/**
 * 듣는 담당. 들린 말이 비서에게 한 말인지를 비서보다 먼저 가린다.
 * 조작하는 비서가 주변 말소리를 읽느라 차례를 쓰지 않고, 무시할 말 때문에 하던 조작이 끊기지 않게 한다.
 * 글만 보고 바로 답해야 하므로 작고 빠른 모델을 쓰고, 화면은 보지 않는다.
 */
const MODEL = process.env.LIPSYNC_LISTENER_MODEL || 'claude-haiku-5-5'
/** off 면 듣는 담당을 두지 않고 예전처럼 비서가 모두 가린다. */
export const enabled = process.env.LIPSYNC_LISTENER !== 'off'
/** 이 안에 답하지 못하면 비서가 직접 가린다. */
const LIMIT_SEC = Number(process.env.LIPSYNC_LISTENER_SEC) || 6

const me = role('듣는 담당', LISTENER_PROMPT, () => ({}), [], { model: MODEL, effort: null, maxAsks: 40, noWeb: true, eager: true })

export const warm = () => void (enabled && me.warm())

export interface Heard {
  text: string
  /** 비서가 일하는 중인지. */
  working: boolean
  /** 비서가 하고 있거나 방금 받은 일. */
  doing: string
  todos: string
  /** 비서가 사용자에게 마지막으로 한 답. */
  lastAnswer: string
  /** 바로 앞에 들은 말과 그 말이 끝난 뒤 지난 초. */
  before?: { text: string; after: number }
}

/** 비서에게 한 말이면 true, 아니면 false, 가리지 못했으면 null. */
export async function judge(h: Heard): Promise<boolean | null> {
  const began = Date.now()
  const body = [
    `[비서의 상태] ${h.working ? '일하는 중' : '쉬는 중'}`,
    h.doing && `[비서가 받은 일]\n${h.doing.slice(0, 600)}`,
    h.todos && `[할 일 목록]\n${h.todos.slice(0, 600)}`,
    h.lastAnswer && `[비서가 마지막으로 한 답]\n${h.lastAnswer.slice(0, 400)}`,
    h.before && `[바로 앞에 들은 말] "${h.before.text}" (그 말이 끝나고 ${h.before.after.toFixed(1)}초 뒤에 이 말이 시작됐다)`,
    `[들린 말]\n${h.text}`,
  ].filter(Boolean).join('\n\n')
  const answer = await me.ask([{ type: 'text', text: body }], LIMIT_SEC)
  const verdict = answer.includes(HEED) ? true : answer.includes(IGNORE) ? false : null
  console.error(`듣는 담당: ${verdict === null ? '가리지 못함' : verdict ? '받아들임' : '무시함'} (${((Date.now() - began) / 1000).toFixed(1)}초) "${h.text.slice(0, 40)}"`)
  return verdict
}

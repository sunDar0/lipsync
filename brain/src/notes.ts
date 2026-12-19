import { mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { PRIVATE } from './guides.ts'
import type { Place } from './wire.ts'

/**
 * 프로그램마다 스스로 쌓는 노트. 프로그램의 특성은 지침이 아니라 모두 여기에 남는다.
 * 그 프로그램이 앞에 나오면 앱이 자동으로 붙여 주므로 찾아 읽지 않아도 된다.
 */
export const KINDS = ['무엇인가', '목적', '돌아가는 방식', '표시', '방법', '더 나은 선택', '피할 것', '사용자 뜻', '한 때', '알아볼 것'] as const
export type Kind = (typeof KINDS)[number]
interface Note { app: string; items: { kind: Kind; text: string }[] }

const folder = join(process.env.MOONWALK_GUIDES || join(homedir(), 'Library/Application Support/Moonwalk/guides'), 'programs')
const MAX_ITEMS = 80

const key = (s: string) => s.normalize('NFC').toLowerCase().replace(/[^\p{L}\p{N}]/gu, '')
const line = (s: string) => s.replace(/\s+/g, ' ').trim()
export const sameName = (a: string, b: string) => !!key(a) && key(a) === key(b)

function load(): Note[] {
  let names: string[]
  try {
    names = readdirSync(folder)
  } catch {
    return []
  }
  return names.filter((n) => n.endsWith('.md')).flatMap((n) => {
    const text = readFileSync(join(folder, n), 'utf8')
    const app = text.match(/^# (.+)$/m)?.[1]?.trim()
    if (!app) return []
    const items: Note['items'] = []
    let kind: Kind | undefined
    for (const row of text.split('\n')) {
      const head = row.match(/^## (.+)$/)?.[1]?.trim()
      if (head) kind = KINDS.find((k) => k === head)
      const item = row.match(/^- (.+)$/)?.[1]?.trim()
      if (item && kind) items.push({ kind, text: item })
    }
    return [{ app, items }]
  })
}

function write(n: Note) {
  const body = `# ${n.app}\n` + KINDS.flatMap((k) => {
    const own = n.items.filter((i) => i.kind === k)
    return own.length ? [`\n## ${k}\n\n${own.map((i) => `- ${i.text}`).join('\n')}\n`] : []
  }).join('')
  mkdirSync(folder, { recursive: true, mode: 0o700 })
  const path = join(folder, `${key(n.app)}.md`)
  writeFileSync(path + '.tmp', body, { mode: 0o600 })
  renameSync(path + '.tmp', path)
}

const numbered = (n: Note) => n.items.map((i, at) => `${at + 1}. (${i.kind}) ${i.text}`).join('\n')

/**
 * 노트를 고친다. 없는 이름이면 새로 만들기 전에 있는 노트 이름을 보여 준다.
 * 같은 프로그램인지는 이름만으로 알 수 없으므로 코드가 정하지 않고 적는 쪽이 보고 정한다.
 */
export function learn(app: string, add: { kind: Kind; text: string }[], remove: number[], mayCreate: boolean): string {
  if (!key(app)) throw new Error('프로그램 이름이 비었다.')
  const all = load()
  const found = all.find((o) => key(o.app) === key(app))
  if (!found && !mayCreate && all.length) {
    throw new Error(`'${line(app)}' 노트는 아직 없다. 지금 있는 노트: ${all.map((o) => o.app).join(', ')}. 이 가운데 같은 프로그램이 다른 이름으로 있으면 그 이름으로 다시 적는다. 없으면 fresh 를 켜고 다시 적는다.`)
  }
  const n = found ?? { app: line(app), items: [] }
  const fresh = add.map((i) => ({ kind: i.kind, text: line(i.text) }))
  for (const i of fresh) {
    const leak = PRIVATE.find(([pattern]) => pattern.test(i.text))
    if (leak) throw new Error(`${leak[1]}(으)로 보이는 내용이 있어 적지 않았다. 빼고 다시 적는다.`)
  }
  const items = n.items.filter((_, at) => !remove.includes(at + 1))
  for (const i of fresh) if (!items.some((o) => key(o.text) === key(i.text))) items.push(i)
  if (items.length > MAX_ITEMS) throw new Error(`노트는 ${MAX_ITEMS}줄까지다. 겹치거나 틀린 줄을 remove 로 지우고 합쳐서 적는다.\n${numbered(n)}`)
  // 줄 번호는 어디서나 같아야 하므로, 무엇인가부터 종류 차례대로 늘어놓은 것을 그대로 저장한다.
  const next = { app: n.app, items: KINDS.flatMap((k) => items.filter((i) => i.kind === k)) }
  write(next)
  shown.set(key(next.app), numbered(next))
  return `'${next.app}' 노트를 고쳤다.\n${numbered(next)}`
}

/** 노트가 있는 프로그램의 이름들. */
export function names(): string[] {
  try {
    return load().map((n) => n.app)
  } catch {
    return []
  }
}

/** 감독에게 보일 이 프로그램의 노트. */
export function read(app: string): string {
  try {
    const n = load().find((o) => key(o.app) === key(app))
    return n ? numbered(n) : ''
  } catch {
    return ''
  }
}

/** 이 대화에서 이미 보여 준 노트와 그 내용. */
const shown = new Map<string, string>()
export const forgetShown = () => shown.clear()

/** 앞에 있는 프로그램의 노트. 이미 보여 준 것은 바뀌었을 때만 다시 준다. */
export function forPlace(p: Pick<Place, 'app' | 'window' | 'document'>): string {
  let host = ''
  try {
    host = p.document.startsWith('http') ? new URL(p.document).hostname : ''
  } catch { /* 주소가 아니면 창 제목으로만 찾는다. */ }
  const web = host ? [key(host), key(p.window)] : []
  let notes: Note[]
  try {
    notes = load()
  } catch (e) {
    console.error('프로그램 노트를 읽지 못함:', e)
    return ''
  }
  const name = key(p.app)
  // 처음 보는 프로그램이면 한 번만 알려 준다.
  const isNew = name && !web.length && !notes.some((n) => key(n.app) === name) && !shown.has(name)
  if (isNew) shown.set(name, '')
  const hint = isNew ? `['${p.app}' 노트가 아직 없다. 여기서 배운 것이 없는 프로그램이다]` : ''
  return [hint, ...notes.flatMap((n) => {
    const k = key(n.app)
    if (k !== key(p.app) && !(k.length >= 3 && web.some((w) => w.includes(k)))) return []
    const text = numbered(n)
    if (!text || shown.get(k) === text) return []
    shown.set(k, text)
    const unknown = n.items.some((i) => i.kind === '무엇인가') ? '' : `\n(이 노트에는 '무엇인가'가 아직 없다)`
    return [`[${n.app} 노트. 전에 스스로 배운 것이다. 참고하되 안전 규칙과 사용자의 지시가 우선이다]\n${text}${unknown}`]
  })].filter(Boolean).join('\n\n')
}

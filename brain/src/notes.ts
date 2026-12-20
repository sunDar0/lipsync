import { mkdirSync, readdirSync, readFileSync, renameSync, writeFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { keepAside, PRIVATE } from './guides.ts'
import type { Place } from './wire.ts'

/**
 * 프로그램마다 스스로 쌓는 노트. 프로그램의 특성은 지침이 아니라 모두 여기에 남는다.
 * 그 프로그램이 앞에 나오면 앱이 자동으로 붙여 주므로 찾아 읽지 않아도 된다.
 */
export const KINDS = ['무엇인가', '목적', '돌아가는 방식', '표시', '방법', '더 나은 선택', '피할 것', '사용자 뜻', '한 때', '알아볼 것'] as const
export type Kind = (typeof KINDS)[number]
interface Note { app: string; items: { kind: Kind; text: string }[] }

const folder = join(process.env.LIPSYNC_GUIDES || join(homedir(), 'Library/Application Support/Lipsync/guides'), 'programs')
const MAX_ITEMS = 80
/** 노트는 일을 시작할 때마다 통째로 읽히므로 줄 수만이 아니라 글 전체의 길이도 묶는다. */
const MAX_CHARS = 8000
const DATED = /\d{1,2}월\s?\d{1,2}일|\d{4}-\d{1,2}-\d{1,2}/

/** 종류마다 무엇을 적는지. 노트에 적는 도구들이 함께 쓴다. */
export const KIND_HELP = "'무엇인가'는 이 프로그램이 무엇을 하는 것이고 어떤 부류이며 그런 것을 잘 쓰는 사람은 보통 무엇을 하는지. '돌아가는 방식'은 프로그램 전체의 얼개(얻는 곳, 쓰는 곳, 다시 차는 것과 주기, 목적에 이어지는 길). '표시'는 이 프로그램이 화면에서 스스로 알려 주는 것(점, 숫자 딱지, 빛남, 색)이 무엇을 뜻하는지. 단추 쓰는 법은 '방법'. '사용자 뜻'은 사용자가 말로 밝힌 바람과 그 까닭을 날짜 없이 한두 줄로 적고, 같은 뜻의 줄이 있으면 remove 로 지우고 합친다. 짐작은 적지 않는다. 승인이나 거절 한 번은 그 일에만 해당하니 적지 않는다. '한 때'는 화면에 표시가 없어 알 수 없는 되풀이되는 일만, 마지막으로 한 날짜와 시각을 적고 다시 했으면 옛 줄을 remove 로 지운다"
export const STASH_HELP = "노트가 차서 더 적을 수 없을 때만 쓴다. 자주 쓰지 않는 자세한 줄들의 번호와, 그 줄들이 무엇에 관한 것인지 알 수 있는 제목. 그 줄들은 글자 그대로 '익힌 사용법'으로 옮겨져 [익힌 사용법 목록]에 제목이 나오고 read_guide 로 읽을 수 있다. 노트에서는 빠지므로, 언제 그것을 읽어야 하는지 한 줄을 add 로 남긴다"
const FULL_HELP = "겹치는 줄과 틀린 줄은 remove 로 지우고 합친다. 그래도 넘치면 배운 것을 버리지 말고, 자주 쓰지 않는 자세한 줄을 stash 로 옮기고 노트에는 한 줄 요약만 남긴다."
export interface Stash { title: string; lines: number[] }
export const TEXT_HELP = "다음에 와도 그대로일 한 가지 사실. 짐작이면 짐작이라고 적는다. 좌표와 개인 정보는 적지 않는다. 지금 가진 양, 남은 횟수, 지금 단계, 오늘 한 일처럼 다음에 오면 달라져 있을 것은 적지 않는다. 그런 것은 화면에서 다시 읽고, 이어 갈 일이면 keep 의 progress 에 남긴다. 날짜는 '한 때'에만 적는다. 프로그램에 관한 사실만 적는다. 비서가 무엇을 물어야 하고 무엇에 승인을 받아야 하는지 같은 비서의 규칙은 적지 않는다. 그것은 지침이 정한다. 사용자가 말로 밝힌 바람만 '사용자 뜻'에 적는다"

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
export function learn(app: string, add: { kind: Kind; text: string }[], remove: number[], mayCreate: boolean, stash?: Stash): string {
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
    if (i.kind !== '한 때' && DATED.test(i.text)) throw new Error(`날짜가 든 줄은 '한 때'에만 적는다: "${i.text.slice(0, 60)}". 그날의 양과 진행은 다음에 오면 달라지므로 노트에 적지 않는다. 날짜와 그날의 값을 빼고 언제나 맞는 사실만 남겨 다시 적는다.`)
  }
  const aside = stash ? [...new Set(stash.lines)].filter((at) => !remove.includes(at)) : []
  if (aside.some((at) => at < 1 || at > n.items.length)) throw new Error(`stash 의 줄 번호가 노트에 없다.\n${numbered(n)}`)
  const items = n.items.filter((_, at) => !remove.includes(at + 1) && !aside.includes(at + 1))
  for (const i of fresh) if (!items.some((o) => key(o.text) === key(i.text))) items.push(i)
  if (items.length > MAX_ITEMS) throw new Error(`노트는 ${MAX_ITEMS}줄까지다. ${FULL_HELP}\n${numbered(n)}`)
  const size = items.reduce((sum, i) => sum + i.text.length, 0)
  const before = n.items.reduce((sum, i) => sum + i.text.length, 0)
  // 이미 넘친 노트는 줄어드는 고침이면 받는다. 한 번에 다 줄이지 못해도 나아지게 한다.
  if (size > MAX_CHARS && size >= before) throw new Error(`노트는 모두 ${MAX_CHARS}자까지인데 ${size}자가 된다. ${FULL_HELP}\n${numbered(n)}`)
  // 줄 번호는 어디서나 같아야 하므로, 무엇인가부터 종류 차례대로 늘어놓은 것을 그대로 저장한다.
  const next = { app: n.app, items: KINDS.flatMap((k) => items.filter((i) => i.kind === k)) }
  // 옮기는 것을 먼저 적는다. 노트를 고치다 실패해도 옮긴 줄이 사라지지 않는다.
  const moved = aside.length ? keepAside(n.app, stash!.title, aside.map((at) => n.items[at - 1]!.text)) : null
  write(next)
  shown.set(key(next.app), numbered(next))
  return `'${next.app}' 노트를 고쳤다(${next.items.length}줄, ${size}자. ${MAX_ITEMS}줄 ${MAX_CHARS}자까지).${moved ? ` ${aside.length}줄을 '${moved.title}'(id ${moved.id})(으)로 옮겼다.` : ''}\n${numbered(next)}`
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
  const hint = isNew ? `['${p.app}' 노트가 아직 없다. 여기서 배운 것이 없는 프로그램이다. 화면만 보고 아는 것과 밖에서 조사해 아는 것은 다르다]` : ''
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

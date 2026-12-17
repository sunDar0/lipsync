import { mkdirSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync, appendFileSync } from 'node:fs'
import { homedir } from 'node:os'
import { join } from 'node:path'
import { PRIVATE } from './guides.ts'
import type { Place } from './wire.ts'

/** 명령 하나의 기록. 입력한 글의 내용, 화면, 비서의 답은 남기지 않는다. */
export interface Entry {
  at: string
  said: string
  did: string[]
}

const KEEP_DAYS = 30
const folder = process.env.VOICE_PILOT_HISTORY || join(homedir(), 'Library/Application Support/VoicePilot/history')
// 주소의 나머지 값에는 로그인 정보가 섞일 수 있어, 다시 여는 데 필요한 것만 남긴다.
const KEEP_PARAMS = new Set(['q', 'query', 'search_query', 'v', 'list', 'page', 'gid', 'tab'])
const SECRET_PATH = /(reset|verify|token|oauth|signin|login|invite|magic)/i
const SECRET_WINDOW = /시크릿|incognito|inprivate|개인정보 보호 브라우징|private browsing/i

const day = (d: Date) => d.toLocaleDateString('sv-SE')
const fileOf = (name: string) => join(folder, `${name}.jsonl`)

function days(): string[] {
  try {
    return readdirSync(folder).filter((n) => /^\d{4}-\d\d-\d\d\.jsonl$/.test(n)).map((n) => n.slice(0, 10)).sort()
  } catch {
    return []
  }
}

/** 오래된 날의 기록을 지운다. */
export function prune() {
  const oldest = new Date()
  oldest.setDate(oldest.getDate() - KEEP_DAYS)
  for (const d of days()) if (d < day(oldest)) rmSync(fileOf(d), { force: true })
}

function read(name: string): Entry[] {
  return readFileSync(fileOf(name), 'utf8').split('\n').flatMap((l) => {
    if (!l) return []
    try {
      return [JSON.parse(l) as Entry]
    } catch {
      return []
    }
  })
}

export const all = (): Entry[] => days().flatMap(read)

export function mask(text: string): string {
  return PRIVATE.reduce((t, [pattern, name]) => t.replace(new RegExp(pattern.source, pattern.flags + 'g'), `(${name} 가림)`), text)
}

function cleanUrl(raw: string): string {
  try {
    const u = new URL(raw)
    if (!/^https?:$/.test(u.protocol)) return ''
    if (SECRET_PATH.test(u.pathname)) return u.origin
    for (const k of [...u.searchParams.keys()]) if (!KEEP_PARAMS.has(k)) u.searchParams.delete(k)
    u.hash = ''
    u.username = u.password = ''
    return u.href
  } catch {
    return ''
  }
}

/** 조작이 끝난 자리를 나중에 다시 찾아갈 수 있게 한 줄로 적는다. */
export function placeLine(p: Place): string {
  if (!p.app || SECRET_WINDOW.test(p.window)) return ''
  const where = p.document.startsWith('/') ? `파일 ${p.document}` : cleanUrl(p.document)
  return mask([p.app, p.window.replace(/ - (Google )?Chrome( - .*)?$/, '').slice(0, 100)].filter(Boolean).join(' / ')) + (where ? ` / ${where}` : '')
}

export function add(e: Entry) {
  mkdirSync(folder, { recursive: true, mode: 0o700 })
  prune()
  appendFileSync(fileOf(day(new Date())), JSON.stringify({ ...e, said: mask(e.said) }) + '\n', { mode: 0o600 })
}

export function line(e: Entry): string {
  const when = new Date(e.at).toLocaleString('ko-KR', { month: 'numeric', day: 'numeric', weekday: 'short', hour: '2-digit', minute: '2-digit', hour12: false })
  return `${when} | 시킨 말: ${e.said}` + (e.did.length ? ` | 한 일: ${e.did.join(' → ')}` : '')
}

export function search(query?: string, date?: string): string {
  const words = (query ?? '').toLowerCase().split(/\s+/).filter(Boolean)
  const found = all().filter((e) => {
    const text = `${e.said} ${e.did.join(' ')}`.toLowerCase()
    return (!date || day(new Date(e.at)) === date) && (!words.length || words.some((w) => text.includes(w)))
  })
  if (!found.length) return '맞는 기록이 없다. query 없이 날짜만 주거나 다른 낱말로 찾는다.'
  const shown = found.slice(-40)
  return (found.length > 40 ? `${found.length}건 중 최근 40건\n` : '') + shown.map(line).join('\n')
}

export function clear() {
  rmSync(folder, { recursive: true, force: true })
}

export function forget(match: (e: Entry) => boolean): number {
  let gone = 0
  for (const d of days()) {
    const old = read(d)
    const left = old.filter((e) => !match(e))
    if (left.length === old.length) continue
    gone += old.length - left.length
    if (!left.length) { rmSync(fileOf(d)); continue }
    writeFileSync(fileOf(d) + '.tmp', left.map((e) => JSON.stringify(e) + '\n').join(''), { mode: 0o600 })
    renameSync(fileOf(d) + '.tmp', fileOf(d))
  }
  return gone
}

export const isOn = (date: string) => (e: Entry) => day(new Date(e.at)) === date

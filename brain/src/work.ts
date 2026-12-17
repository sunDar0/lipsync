import type { HookCallbackMatcher } from '@anthropic-ai/claude-agent-sdk'

/**
 * 간단하지 않은 일은 완성 기준을 먼저 정하고, 기준에 맞을 때까지 고친다.
 * 지침만으로는 잊을 수 있어, 점검하지 않고 끝내려 하면 앱이 되돌려 보낸다.
 */
const MAX_ROUNDS = 8
/** 포기하기 전에 적어도 이만큼은 방법을 바꿔 가며 해 본다. */
const MIN_ROUNDS = 4
let goal = ''
let criteria: string[] = []
let rounds = 0
let acts = 0
let unchecked = 0
let blocked = 0
let passed = false
let searched = false
export const didSearch = () => void (searched = true)
/** 통과시켜 놓고 답에서 흠을 털어놓는 말. */
const ADMITS = /(조금|약간|살짝|일부|미세).{0,24}(남아|남았|보입|보여|어긋|덮|비어|틈|가늘|삐져)/

export function reset() {
  goal = ''
  criteria = []
  rounds = acts = unchecked = blocked = 0
  passed = searched = false
}

/** 조작하기 전에 빠뜨린 순서가 있으면 그 까닭을 돌려준다. */
export function missingStep(saves: boolean): string {
  if (goal && saves && !passed) return '저장은 결과를 굳힌다. 먼저 look 으로 확대해서 보고 review 를 통과한 뒤에 저장만 따로 한다. 저장이 남았다는 것은 흠으로 치지 않는다.'
  if (!goal && acts >= 2) return '간단한 일이 아니다. 더 조작하기 전에 plan 으로 완성 기준과 방법을 정한다. 이미 한 부분은 그대로 두고 이어서 한다.'
  if (rounds >= 2 && !searched) return '두 번 고쳤는데도 맞지 않는다. 더 조작하기 전에 WebSearch 로 이 일을 제대로 하는 방법을 찾는다. 필요하면 plan 을 다시 세운다.'
  return ''
}

export function didAct(saves: boolean) {
  acts++
  // 통과한 결과를 저장하는 것은 다시 점검할 일이 아니다.
  if (saves && passed) return
  unchecked++
  passed = false
}

const listed = () => criteria.map((c, i) => `${i + 1}. ${c}`).join('\n')

export function plan(what: string, want: string[], research: boolean): string {
  goal = what
  criteria = want
  return research
    ? '적었다. 조작하기 전에 WebSearch 로 방법을 찾는다. 찾은 뒤 방법이 달라지면 plan 을 다시 적는다.'
    : '적었다. 고른 방법으로 하고, 끝나면 결과를 확대해서 본 뒤 review 로 기준과 견준다.'
}

/** 세운 기준이 있는데 아직 다 맞추지 못했다. 이때 나온 말은 답이 아니다. */
export const unfinished = () => goal !== '' && unchecked > 0

export function review(checks: { met: boolean; seen: string }[], flaws: string[], next: string): string {
  if (criteria.length && checks.length !== criteria.length) throw new Error(`기준 ${criteria.length}개를 순서대로 모두 확인한다.\n${listed()}`)
  const missing = checks.flatMap((c, i) => (c.met ? [] : [`${criteria[i] ?? ''} (지금: ${c.seen})`]))
  missing.push(...flaws)
  if (missing.length && !next) throw new Error('맞지 않는 기준이나 흠이 있다. next 에 원인과 다음에 해 볼 방법을 적는다.')
  unchecked = 0
  passed = !missing.length
  if (!missing.length) return '모두 맞는다. 결과를 짧게 말하고 마친다.'
  if (++rounds >= MAX_ROUNDS) return `${MAX_ROUNDS}번 고쳤다. 여기서 멈추고 된 것과 안 된 것을 사실대로 말한다.`
  return `아직 끝나지 않았다(${rounds}번째). 맞지 않는 것: ${missing.join(' / ')}. 답을 말하지 말고 계속 고친다.${rounds >= 2 ? ' 지금 방법으로는 잘 되지 않는다. 같은 방법을 조금씩 바꾸지 말고, WebSearch 로 조사하거나 이 프로그램의 다른 도구를 찾아 방법 자체를 바꾼다.' : ''}`
}

/** 점검 없이 끝내려 할 때만 되돌려 보낸다. 물어보는 중이거나 간단한 일이면 그대로 둔다. */
export const finish: HookCallbackMatcher = {
  hooks: [
    async (input) => {
      if (input.hook_event_name !== 'Stop' || blocked >= 6) return {}
      const said = input.last_assistant_message ?? ''
      if (goal && passed && rounds < MAX_ROUNDS && ADMITS.test(said)) {
        blocked++
        passed = false
        console.error('흠을 남기고 끝내려 해서 되돌려 보냄')
        return { decision: 'block' as const, reason: '통과시켰지만 방금 답에 흠이 남아 있다고 했다. 그 흠을 고친 뒤 다시 점검한다. 프로그램의 한계라 고칠 수 없으면 무엇을 시도했는지 review 의 flaws 와 next 에 적고 다른 방법을 쓴다.' }
      }
      if (goal && rounds > 0 && !passed && (!searched || rounds < MIN_ROUNDS)) {
        blocked++
        console.error(`${rounds}번 고치고 포기하려 해서 되돌려 보냄`)
        return { decision: 'block' as const, reason: `${searched ? '' : '아직 조사해 보지 않았다. WebSearch 로 방법을 찾는다. '}포기하기 전에 이제까지와 원리가 다른 방법으로 plan 을 다시 세워 해 본다. 이 프로그램의 다른 도구, 여러 조각으로 나누어 하기, 이 맥에 있는 다른 프로그램을 차례로 생각한다. 잘못된 부분은 실행 취소로 되돌리고 시작한다.` }
      }
      if (/[?？]\s*$/.test(said) || !unchecked || (!goal && acts < 4)) return {}
      blocked++
      console.error('점검 없이 끝내려 해서 되돌려 보냄')
      return {
        decision: 'block' as const,
        reason: goal
          ? `아직 결과를 기준과 견주지 않았다. 목적: ${goal}\n${listed()}\nlook 으로 결과를 확대해서 보고 review 를 부른다.`
          : '여러 번 조작했는데 결과를 점검하지 않았다. look 으로 결과를 보고, 사용자가 바란 것과 견주어 review 를 부른다.',
      }
    },
  ],
}

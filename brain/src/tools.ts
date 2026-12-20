import { createSdkMcpServer, tool } from '@anthropic-ai/claude-agent-sdk'
import { z } from 'zod'
import * as guides from './guides.ts'
import * as notes from './notes.ts'
import * as history from './history.ts'
import * as outgoing from './outgoing.ts'
import * as work from './work.ts'
import * as schedule from './schedule.ts'
import * as todos from './todos.ts'
import { callApp, send, type AppTool } from './wire.ts'

const step = z.object({
  action: z.enum(['click', 'point', 'menu', 'type', 'key', 'scroll', 'drag', 'open_app', 'open_url', 'open_file', 'wait']),
  target: z.number().int().optional().describe('click, point, scroll: 최근 요소 목록의 번호'),
  x: z.number().optional().describe('click, point, scroll, drag 시작점: 이미지 픽셀 좌표'),
  y: z.number().optional(),
  to_x: z.number().optional().describe('drag 끝점'),
  to_y: z.number().optional(),
  button: z.enum(['left', 'right']).optional(),
  moving: z.boolean().optional().describe('click: 화면에서 떠다니거나 움직이는 것을 누를 때 켠다. x, y 에는 방금 받은 그림에서 그것의 한가운데를 적는다. 앱이 누르는 순간에 화면을 다시 찍어 그 모습이 지금 있는 자리를 찾아 누른다. 못 찾으면 누르지 않고 알려 준다'),
  count: z.number().int().min(1).max(3).optional().describe('click 횟수. 두 번 누르기는 2'),
  text: z.string().optional().describe('type: 입력할 글. 줄바꿈과 탭은 실제 키로 눌린다. point: 그 자리 옆에 띄울 짧은 안내'),
  keys: z.string().optional().describe('key: cmd+shift+t, return, esc, down 같은 조합'),
  direction: z.enum(['up', 'down', 'left', 'right']).optional(),
  amount: z.number().min(0.1).max(10).optional().describe('scroll: 화면 높이의 배수. 기본 0.7'),
  app: z.string().optional().describe('click: 앞쪽 앱이 아닌 다른 앱의 창을 좌표로 누를 때 그 앱 이름'),
  path: z.string().optional().describe('menu: 앞쪽 앱의 메뉴를 열지 않고 바로 실행한다. 예: 파일 > 내보내기. open_file: 열 문서나 폴더의 전체 경로'),
  name: z.string().optional().describe('open_app: 앱 이름. click: 누르려는 대상의 이름'),
  url: z.string().optional(),
  ms: z.number().int().min(50).max(5000).optional(),
})

/** 이번 일에서 실제로 성공한 조작이 있었는지. 해 보지 않은 방법은 저장하지 못하게 한다. */
let acted = false
/** 이번 일에서 거쳐 간 자리와 실행한 메뉴. 입력한 글의 내용은 담지 않는다. */
let did: string[] = []
export function startTurn(): string[] {
  const done = did
  work.reset()
  acted = false
  did = []
  return done
}

function note(line: string) {
  if (line && did.at(-1) !== line && did.length < 12) did.push(line)
}

type Step = z.infer<typeof step>
/** 감독이 읽을 수 있게 조작 하나를 한 줄로 적는다. */
const brief = (s: Step) =>
  [s.action, s.name, s.path, s.keys, s.url, s.text && `"${s.text.slice(0, 60)}"`, s.target !== undefined && `요소 ${s.target}`, s.x !== undefined && `(${Math.round(s.x)}, ${Math.round(s.y ?? 0)})`]
    .filter(Boolean).join(' ')

let onForget: (gone: ((e: history.Entry) => boolean) | null) => void = () => {}
export function whenForgotten(f: typeof onForget) {
  onForget = f
}

/** 값을 실은 주소를 사용자가 말한 적 없는 사이트로 여는 조작이면, 모델이 적지 않았어도 승인을 받게 한다. */
function netted(args: unknown): { args: unknown; hosts: string[] } {
  const a = args as { steps?: Step[]; risky?: string }
  const caught = (a.steps ?? []).filter((s) => s.action === 'open_url' && s.url).map((s) => outgoing.carries(s.url!, work.saidText())).filter((c) => c !== null)
  if (!caught.length) return { args, hosts: [] }
  // 모델이 적지 않은 위험을 앱이 잡아낸 것이니 사용자가 시킨 일로 치지 않는다.
  return { args: { ...a, asked: false, risky: [a.risky, ...caught.map((c) => c.why)].filter(Boolean).join(' / ') }, hosts: caught.map((c) => c.host) }
}

async function forward(name: AppTool, raw: unknown) {
  const net = name === 'act' ? netted(raw) : { args: raw, hosts: [] }
  const args = net.args
  const r = await callApp(name, args)
  if (name === 'act') {
    const steps = (args as { steps: Step[] }).steps
    work.didAct()
    const why = (args as { why?: string }).why
    const expect = (args as { expect?: string }).expect
    const seen = (args as { seen?: string[] }).seen
    const risky = (args as { risky?: string }).risky
    if (seen?.length) work.sawMore(seen)
    // 밖으로 나간 것을 남긴다. 글의 내용은 적지 않는다.
    const done = [...r.text.matchAll(/^(\d+)\. 완료/gm)].map((m) => steps[+m[1]! - 1]).filter((s) => s !== undefined)
    for (const s of done) {
      if (s.action === 'open_url' && s.url) {
        try {
          const u = new URL(s.url.includes('://') ? s.url : `https://${s.url}`)
          let load = u.search + u.hash
          try {
            load = decodeURIComponent(load)
          } catch { /* 풀리지 않으면 그대로 센다 */ }
          outgoing.log('주소 열기', u.hostname + u.pathname, load.length)
        } catch { /* 주소가 아니면 앱이 이미 거절했다 */ }
      }
    }
    for (const [, what] of r.text.matchAll(/^승인을 받아 실행함: (.*)$/gm)) outgoing.log('승인받아 실행', what!)
    // 물어서 허락받은 사이트는 다음부터 묻지 않는다.
    if (net.hosts.length && /^승인을 받아 실행함: /m.test(r.text)) net.hosts.forEach(outgoing.trust)
    work.record(`조작${risky ? `(위험: ${risky})` : ''}${why ? `(뜻: ${why})` : ''}${expect ? `(예상: ${expect})` : ''}: ${steps.map(brief).join(' → ')} ⇒ ${r.error ? '실패' : '됨'}${r.place ? `, 앞 창: ${r.place.app} ${r.place.window}` : ''}${/^\d+\. 실패.*$/m.exec(r.text)?.[0] ? ` (${/^\d+\. 실패.*$/m.exec(r.text)![0]})` : ''}`)
    if (r.place?.app) work.setFront(r.place.app)
    if (!r.error) {
      acted = true
      for (const s of (args as { steps: { action: string; path?: string }[] }).steps)
        if (s.action === 'menu' && s.path) note(`메뉴 ${s.path}`)
    }
    if (r.place) note(history.placeLine(r.place))
  }
  const content: ({ type: 'text'; text: string } | { type: 'image'; data: string; mimeType: string })[] =
    [{ type: 'text', text: [r.text, name === 'act' && work.planText(), name === 'act' && todos.deadline(), r.place && notes.forPlace(r.place)].filter(Boolean).join('\n\n') }]
  if (r.image) content.push({ type: 'image', data: r.image, mimeType: 'image/jpeg' })
  if (r.film) content.push({ type: 'image', data: r.film, mimeType: 'image/jpeg' })
  return { content, isError: r.error === true }
}

function local(work: () => string) {
  try {
    return { content: [{ type: 'text' as const, text: work() }] }
  } catch (e) {
    return { content: [{ type: 'text' as const, text: e instanceof Error ? e.message : String(e) }], isError: true }
  }
}

/** 도구 묶음 하나는 대화 하나에만 연결된다. 대화를 새로 열 때마다 새로 만든다. */
export const makeMacServer = () => createSdkMcpServer({
  name: 'mac',
  version: '0.1.0',
  alwaysLoad: true,
  tools: [
    tool(
      'act',
      '맥을 조작한다. steps 를 순서대로 실행하고 단계별 결과와 새 화면을 돌려준다. 한 단계가 실패하면 거기서 멈춘다.',
      {
        steps: z.array(step).min(1).max(20),
        risky: z.string().max(120).describe('이 조작이 되돌릴 수 없는 일을 하면 무엇이 일어나는지 한국어로 한 줄: 다른 사람에게 보내기나 게시, 지우기, 값 치르기, 모아 둔 것(돈, 재화, 아이템, 횟수)을 써서 없애기. 앱이 실행 전에 사용자에게 승인을 받는다. 그런 일이 없거나, 사용자가 이번 일에서 그 범위를 이미 허락했으면 빈 글. 승인받은 일이 조작 여러 번에 걸쳐 끝나면(확인 단추, 나눠서 하는 한 묶음) 남은 조작에도 승인받은 글을 글자 그대로 다시 적는다. 방금 승인받은 것과 같은 글이면 앱이 다시 묻지 않고, 비워 두면 앱이 단추 이름만 보고 한 번 더 묻는다. 승인받은 범위(개수, 횟수, 쓰는 양)를 넘는 일에는 새 글을 적어 다시 승인받는다'),
        asked: z.boolean().optional().describe('risky 를 적었을 때만 쓴다. 사용자가 이번에 바로 이 일을 하라고 시켰으면 true(예: "이 메일 보내 줘"라는 말에 보내기). 다른 일을 하다가 하게 된 것이거나, 시킨 범위에 드는지 확실하지 않으면 false. 승인 창에서 승인과 취소 가운데 어느 쪽을 앞세울지에만 쓰이고, 승인은 그대로 받는다'),
        why: z.string().max(120).optional().describe('이 조작으로 무엇을 이루려는지 한 줄. 뻔한 조작이면 비운다. 감독이 당신의 뜻을 알 수 있게 한다'),
        seen: z.array(z.string().max(80)).max(8).optional().describe('계획에 없는데 화면에서 새로 본 할 것, 또는 계획이 화면과 어긋난 것. 계획 담당에게 넘어간다. 없으면 비운다'),
        expect: z.string().max(120).optional().describe('처음 해 보거나 효과를 확실히 모르는 조작일 때: 무엇이 어떻게 바뀔 것으로 보는지. 결과가 오면 이것과 견준다'),
      },
      (args) => forward('act', args),
    ),
    tool(
      'look',
      '지금 화면을 다시 본다. region 을 주면 그 부분만 확대해서 본다.',
      {
        display: z.number().int().optional().describe('볼 모니터 번호. 없으면 지금 보던 모니터'),
        whole: z.boolean().optional().describe('앞 창만 크게 본 그림을 받고 있을 때, 모니터 전체를 보려면 켠다'),
        region: z
          .object({ x: z.number(), y: z.number(), width: z.number(), height: z.number() })
          .optional()
          .describe('마지막으로 받은 화면 그림의 픽셀 기준 영역'),
      },
      (args) => forward('look', args),
    ),
    tool(
      'reflex',
      '보고 누르기에는 너무 빠른 일에 쓴다. 당신이 한 번 보고 한 번 누르는 데는 몇 초가 걸린다. 1초 안에 반응해야 하는 일(움직이는 것을 피하거나 맞추기, 때를 맞춰 누르기)은 규칙을 정해 앱에 맡긴다. 앱이 정해 둔 자리를 초당 수십 번 지켜보다가 변화가 보이는 순간 키나 클릭을 보낸다. seconds 가 지나면 무슨 일이 있었는지가 돌아온다: 규칙마다 움직인 때, 지금 화면, 그리고 그동안의 화면을 시간 차례로 모은 기록 그림. 기록 그림에서 규칙이 무엇을 보고 움직였는지, 놓친 것은 무엇인지, 누른 뒤 어떻게 됐는지를 읽고 규칙을 고친다. keep 을 켜면 결과가 돌아온 뒤에도 규칙이 계속 돌아서, 하던 것을 세우지 않고 고쳐 나갈 수 있다. 다시 부르면 돌아가는 채로 규칙만 바뀐다. rules 없이 부르면 규칙은 그대로 두고 다음 seconds 동안의 기록을 받는다. 돌아가는 규칙이 없을 때 rules 없이 부르면 아무것도 누르지 않고 지켜보기만 한다: 흘러가는 화면(직접 하는 일의 화면, 다른 사람이 해 보이는 영상)이 기록 그림으로 온다. 기록 그림의 칸마다 위쪽에 가로 좌표 눈금이 있고, 칸의 설명에 세로 범위가 적혀 있다. 당신이 쓰는 좌표 그대로이니 자리와 거리를 수치로 읽는다. 남이 하는 것에서 언제 반응하는지를 배우려면 그냥 지켜보지 않고, 반응이 드러나는 자리(움직이는 주체가 평소에 있는 자리)에 누르지 않는 규칙을 건다. 주체가 움직일 때마다 그 직전의 화면이 남으니, 그때 상대가 얼마나 가까이 와 있었는지를 눈금으로 잰다. 그 거리가 당신이 걸 규칙의 자리다. 보는 화면과 직접 할 화면의 크기가 다르면 두 화면에 함께 보이는 것(주체의 너비)을 단위로 삼아 옮긴다.',
      {
        rules: z.array(z.object({
          region: z.object({ x: z.number(), y: z.number(), width: z.number(), height: z.number() }).describe('지켜볼 자리. 마지막으로 받은 화면 그림의 픽셀 기준. 기록 그림의 좌표가 아니다'),
          drift: z.object({ x: z.number().default(0), y: z.number().default(0), width: z.number().default(0), height: z.number().default(0) }).optional().describe('1초마다 region 을 얼마나 옮기고 키울지. 시간이 갈수록 빨라지는 일에 쓴다'),
          when: z.enum(['object', 'change', 'color']).default('object').describe('object: 바탕과 밝기가 뚜렷이 다른 것이 그 자리에 들어오면. 바탕이 한 가지 색일 때 맞다. change: 그 자리가 시작할 때의 모습과 달라지면. within_ms 를 주면 그만큼 전의 모습과 견주어, 천천히 변하는 것은 지나치고 갑자기 변한 것만 잡는다. color: like 로 가리킨 색이 그 자리에 들어오면. 여러 가지가 지나가는데 그 가운데 한 가지에만 반응해야 할 때, 바탕이 복잡할 때 쓴다'),
          like: z.object({ x: z.number(), y: z.number() }).optional().describe('when 이 color 일 때: 찾을 색이 보이는 점. 방금 받은 화면 그림에 그것이 보일 때, 그 몸통 한가운데를 고른다. 앱이 그 점의 색을 읽어 결과에 [찾는 색 #RRGGBB]로 적어 준다. 화면은 계속 지나가므로 다음에 부를 때 같은 점을 주면 다른 색이 읽힌다. 그때는 color 를 쓴다'),
          color: z.string().regex(/^#?[0-9a-fA-F]{6}$/).optional().describe('when 이 color 일 때: 찾을 색을 #RRGGBB 로 바로 준다. 앞서 결과에 적힌 색을 그대로 이어 쓸 때, 색을 알고 있을 때 쓴다. like 보다 먼저 쓰인다'),
          tolerance: z.number().min(10).max(300).default(90).describe('color 일 때 색이 얼마나 달라도 같은 것으로 볼지. 비슷한 색의 다른 것까지 잡히면 줄이고, 놓치면 늘린다'),
          within_ms: z.number().min(0).max(5000).optional().describe('change 일 때: 이만큼 전의 모습과 견준다. 저절로 조금씩 변하는 표시가 갑자기 크게 변한 때(무엇에 맞았을 때, 무엇을 얻었을 때)를 잡는 데 쓴다. 200~500이 보통이다'),
          percent: z.number().min(0.5).max(90).default(4).describe('그 자리의 몇 %가 그래야 하는지'),
          key: z.string().optional().describe('누를 키. 예: space, up, cmd+z. key 도 click 도 없으면 누르지 않고 지켜보기만 하는 규칙이다. 달라진 때와 그 직전의 화면 두 장이 기록에 남는다. 결과를 알려 주는 표시(남은 양을 나타내는 막대, 점수, 경고)에 걸어 두면 무엇이 잘못됐는지 세우지 않고 알 수 있다. 누르는 규칙을 처음 걸 때 함께 건다. 이것이 없으면 규칙이 맞았는지 틀렸는지를 알 길이 없다'),
          click: z.object({ x: z.number(), y: z.number() }).optional().describe('누를 자리. key 대신'),
          click_found: z.boolean().optional().describe('key 나 click 대신: 찾은 것이 있는 바로 그 자리를 누른다. 어디에 나타날지 모르는 것을 누를 때 쓴다. region 은 그것이 나타날 수 있는 범위 전체로 잡고, 다른 것이 섞이지 않게 when 을 color 로 해서 그것만의 색을 준다'),
          hold_ms: z.number().min(0).max(5000).default(0).describe('키를 누르고 있을 시간. 0이면 눌렀다 바로 뗀다. 누르고 있는 동안 조건이 다시 맞으면 그만큼 더 누르고 있는다'),
          delay_ms: z.number().min(0).max(2000).default(0).describe('보인 뒤 얼마 있다가 누를지'),
          cooldown_ms: z.number().min(30).max(5000).default(250).describe('한 번 움직인 뒤 이 규칙이 다시 움직일 수 있을 때까지'),
        })).max(6).optional(),
        seconds: z.number().min(1).max(300).default(30).describe('얼마 뒤에 결과를 받을지. 기록 그림은 길이와 상관없이 열두 칸까지라, 길게 잡을수록 성기게 보인다. 규칙을 고치는 동안에는 10~20초로 잡고, 규칙이 맞는 것을 본 뒤에 늘린다'),
        keep: z.boolean().optional().describe('결과가 돌아온 뒤에도 규칙을 계속 돌린다. 사용자가 말하거나 직접 손을 대거나, 앞쪽 앱이 바뀌거나, 당신이 45초 동안 다시 부르지 않으면 멈춘다'),
        view: z.object({ x: z.number(), y: z.number(), width: z.number(), height: z.number() }).optional().describe('기록 그림에 남길 범위. 주지 않으면 앞 창 전체다. 볼 것이 창의 한 부분(영상, 놀이판)이면 그 부분만 주어야 기록 그림에서 크게 보인다'),
        stop: z.boolean().optional().describe('돌려 둔 규칙을 멈춘다. save 를 함께 주면 멈추기 전에 저장한다'),
        save: z.string().min(1).max(40).optional().describe('지금 돌아가는 규칙에 이름을 붙여 이 프로그램의 것으로 저장한다. 자리는 창 안의 비율로 저장돼서 창의 크기나 위치가 달라져도 맞는다. 수치로 통한 것을 확인한 규칙을 저장한다. 같은 이름이면 덮어쓴다'),
        about: z.string().max(300).optional().describe('save 와 함께: 이 규칙이 어떤 상황의 것이고 얼마나 통했는지를 한국어로. 다음에 고를 때 읽는다'),
        load: z.string().min(1).max(40).optional().describe('저장해 둔 규칙을 이름으로 불러와 돌린다. [저장해 둔 빠른 규칙]에 있는 이름을 쓴다. rules 는 주지 않는다'),
        start_key: z.string().optional().describe('지켜보기 시작하면서 한 번 누를 키. 시작 키가 따로 있을 때'),
        stop_still: z.object({
          region: z.object({ x: z.number(), y: z.number(), width: z.number(), height: z.number() }),
          ms: z.number().min(300).max(10000).default(1500),
        }).optional().describe('이 자리가 이만큼 움직이지 않으면 끝난 것으로 보고 멈춘다'),
      },
      async (args) => {
        // 계획 담당의 첫 계획이 오기 전에 누르는 규칙을 돌리려 하면, 한 번은 돌리지 않고 사실을 알린다. 그대로 갈지는 비서가 정한다.
        const presses = args.load || (args.rules ?? []).some((r: { key?: string; click?: unknown; click_found?: boolean }) => r.key || r.click || r.click_found)
        if (presses && work.firstRun()) {
          console.error('첫 계획 전에 누르는 규칙을 돌리려 해서 한 번 돌려보냄')
          return local(() => '아직 돌리지 않았다. 계획 담당의 첫 계획이 아직 오지 않았다(보통 30초 안에 온다). 이 일이 틀려도 잃는 것이 없고 다시 할 수 있으면 같은 인자로 다시 부르면 바로 돌아간다. 틀리면 무엇을 잃거나 기회가 정해져 있으면 지금 시작하지 않는다. 계획이 올 때까지 화면을 읽거나 잃는 것이 없는 자료를 지켜보며 준비한다.')
        }
        work.didAct()
        return forward('reflex', args)
      },
    ),
    tool(
      'menus',
      '앞쪽 앱의 메뉴 전체를 열지 않고 읽는다. 단축키도 함께 나온다. 앱의 기능을 모를 때 가장 먼저 쓴다.',
      { query: z.string().optional().describe('이 낱말들 중 하나라도 들어간 항목만. 한국어와 영어를 같이 적어도 된다') },
      (args) => forward('menus', args),
    ),
    tool(
      'watch',
      '오래 걸리는 일을 답을 마친 뒤에도 앱이 뒤에서 지켜보게 한다. 끝나면 앱이 사용자에게 알리거나 then 을 이어서 시킨다.',
      {
        kind: z.enum(['app', 'file', 'text', 'look']).describe('app: 앱 설치가 끝남. 앱 설치에는 항상 이것을 쓴다. file: 파일 내려받기나 내보내기가 끝남. text: 앱 창에 글이 나타나거나 사라짐. look: 셋으로 알 수 없을 때만, after_sec 뒤에 당신이 화면을 다시 확인'),
        what: z.string().min(2).max(60).describe('사용자에게 보일 짧은 이름. 예: 크롬 설치'),
        name: z.string().optional().describe('app: 설치되는 앱 이름. text: 볼 앱 이름'),
        path: z.string().optional().describe('file: 생길 파일의 전체 경로. 모르면 비워 두며, 그러면 다운로드 폴더를 본다'),
        text: z.string().optional().describe('text: 찾을 글. 끝났을 때만 보이거나 끝나면 사라지는 글'),
        gone: z.boolean().optional().describe('text: 글이 사라지면 끝난 것이면 true'),
        after_sec: z.number().min(30).max(3600).optional().describe('look: 몇 초 뒤에 확인할지'),
        then: z.string().max(300).optional().describe('사용자가 끝난 뒤에 하라고 시킨 일만. 시키지 않았으면 비운다'),
        limit_min: z.number().min(1).max(240).optional().describe('최대 몇 분 지켜볼지. 기본 60'),
        todo: z.number().int().optional().describe('이 일이 [할 일 목록]에 있으면 그 번호'),
      },
      async ({ todo, ...args }) => {
        const r = await forward('watch', args)
        const text = r.content[0]?.type === 'text' ? r.content[0].text : ''
        const watch = Number(text.match(/\(id (\d+)\)/)?.[1])
        if (!r.isError && watch) {
          const known = todo !== undefined && todos.pending().some((t) => t.id === todo)
          if (known) todos.set(todo, { state: 'watch', watch })
          else todos.add(args.what, 'watch', { watch })
        }
        return r
      },
    ),
    tool(
      'unwatch',
      '지켜보기를 그만둔다. id 가 없으면 전부.',
      { id: z.number().int().optional() },
      async (args) => {
        const r = await forward('unwatch', args)
        if (!r.isError) todos.watched(args.id ?? null, 'cancelled')
        return r
      },
    ),
    tool(
      'hide',
      '사용자가 보지 말라고 한 창이나 프로그램을 가리거나, 다시 봐도 된다고 한 것을 푼다. 가린 것은 그림과 글자 목록에 나오지 않고 누를 수도 없다. 프로그램을 통째로 가린 것은 사용자가 풀 때까지 남고, 창 하나만 가린 것은 그 창이 닫히면 끝난다. 결과로 지금 가려 둔 것의 목록이 온다.',
      {
        on: z.boolean().describe('가리면 true, 다시 보이면 false'),
        app: z.string().default('').describe('프로그램 이름. 비우면 가릴 때는 지금 앞에 있는 프로그램, 풀 때는 가려 둔 것 전부'),
        window: z.string().default('').describe('그 프로그램의 창 하나만 가릴 때: 그 창 제목의 일부. 비우면 프로그램 전체'),
      },
      (args) => forward('hide', args),
    ),
    tool(
      'voice',
      '앱이 누구 목소리의 말을 전할지에 대해 사용자가 한 말을 처리한다. 앱은 일을 가장 많이 시킨 목소리를 스스로 익혀 주인으로 정하고, 그 뒤로는 그 목소리의 말만 전한다. 결과로 지금 상태가 온다.',
      {
        action: z.enum(['status', 'relearn', 'off', 'on', 'mine']).describe(
          'status: 지금 상태를 본다. relearn: 익힌 것을 지우고 처음부터 다시 익힌다. off: 누구 말이든 전하게 한다. on: 다시 주인 목소리만 전하게 한다. mine: 방금 다른 목소리라고 넘긴 말이 사실은 사용자 것이라고 할 때',
        ),
      },
      (args) => forward('voice', args),
    ),
    tool(
      'speak',
      '답을 소리로도 읽을지 정한다. 사용자가 소리 내서 읽어 달라거나 읽지 말라고 했을 때 쓴다.',
      { on: z.boolean().describe('소리로 읽으면 true, 글로만 보이면 false') },
      (args) => forward('speak', args),
    ),
    tool(
      'keep',
      '사용자가 멈추라고 할 때까지 되풀이할 일을 시작하거나, 한 차례를 마치며 진행 상황을 적는다. 답을 마치면 앱이 wait_sec 뒤에 다음 차례를 시킨다. "계속해", "멈출 때까지"라고 시킨 일에만 쓴다.',
      {
        id: z.number().int().optional().describe('[할 일 목록]에 있는 번호. 처음 시작할 때는 비운다'),
        what: z.string().min(2).max(120).optional().describe('처음 시작할 때, 그리고 사용자가 도중에 한 말이 목표 자체를 바꾸는 것이라고 판단했을 때만: 무엇을 계속하는지. 사용자가 말한 목표와 조건을 빠뜨리지 않는다. 목표가 그대로면 비운다'),
        progress: z.string().max(300).optional().describe('지금 단계와 수치, 이번 차례에 받은 것과 쓴 것과 나아간 것. 진전이 있는지 다음에 견줄 수 있게 숫자로 적는다'),
        order: z.string().max(200).optional().describe('계속하는 동안 사용자가 새로 덧붙인 지시. 목표는 그대로이고 그 목표를 이루는 데 필요한 지시일 때 쓴다. 다음 차례에도 지킬 수 있게 무엇을 어떻게 바꾸는지 풀어서 적는다'),
        stuck: z.string().max(300).optional().describe('이번 차례에 지거나, 실패하거나, 막혀서 넘지 못한 것이 있을 때만 적는다. 무엇을 하다가 얼마나 모자랐는지, 무엇이 얼마나 채워지면 다시 올지. 적으면 감독이 살펴본다'),
        wait_sec: z.number().min(1).max(600).optional().describe('다음 차례까지 쉴 시간. 바로 할 일이 남았으면 1. 저절로 진행되는 것만 남고 그동안 할 일이 하나도 없을 때만 길게'),
        for_min: z.number().min(0.2).max(1440).optional().describe('사용자가 "10분 동안"처럼 얼마 동안 하라고 했을 때만: 지금부터 몇 분 뒤에 끝낼지. 그때가 되면 앱이 마무리를 시킨다'),
      },
      async ({ id, what, progress, order, stuck, wait_sec, for_min }) => {
        // 처음 시작할 때 감독이 이 일을 잘한다는 것이 무엇인지 정한다. 비서는 그 기준으로 진전을 잰다.
        const fresh = id === undefined && !todos.keeping() && !!what
        const aim = fresh ? await work.aim(what!) : ''
        return local(() => {
          if (stuck) work.gotStuck(stuck)
          const patch = { state: 'keep' as const, ...(progress !== undefined && { note: progress }), wait: wait_sec ?? 3 }
          const now = todos.keeping()
          if (order) Object.assign(patch, { orders: [...(now?.orders ?? []), order].slice(-20) })
          if (for_min) Object.assign(patch, { until: Date.now() + for_min * 60_000 })
          if (id !== undefined && id !== now?.id) todos.set(id, patch)
          // 목표를 바꿀지는 비서가 판단한다. 다만 목표는 사용자의 말로만 바뀌므로, 사용자의 말 없이 앱이 시킨 차례에는 바뀌지 않는다.
          else if (now) {
            const turned = !!what && what !== now.what && !work.isRepeat()
            todos.set(now.id, { ...patch, ...(turned && { what, asked: `${now.asked ?? now.what} ⇒ (목표를 바꾼 말) ${work.lastSaid().split(' / ').pop()}`.slice(-900) }) })
          }
          else if (what) todos.add(what, 'keep', { note: progress ?? '', wait: wait_sec ?? 3, asked: work.lastSaid().slice(0, 600), ...(order && { orders: [order] }), ...(aim && { aim }), ...(for_min && { until: Date.now() + for_min * 60_000 }) })
          else throw new Error('처음 시작할 때는 what 이 있어야 한다.')
          work.record(`계속하는 일: ${what ?? ''} ${progress ?? ''} ${order ? `지시: ${order}` : ''} ${stuck ? `막힌 것: ${stuck}` : ''}`)
          // 목표와 덧붙은 지시가 어떻게 남았는지 기록에 남긴다.
          const kept = todos.keeping()
          if (kept && (fresh || order || what)) console.error(`계속하는 일의 목표: ${todos.text([kept]).replace(/\n\s*잘한다는 기준[^]*$/, '')}`)
          if (fresh) work.keepStarted()
          if (aim) return `적었다. 감독이 정한 기준이다. 이 기준으로 진전을 재고 그대로 따른다.\n${aim}`
          return stuck ? '적었다. 막힌 것은 감독이 살펴본다. 답을 마치면 감독의 말이 온다.' : '적었다. 이번 차례를 마쳤으면 답을 마친다. 다음 차례는 앱이 시킨다.'
        })
      },
    ),
    tool(
      'outgoing',
      '이 맥 밖으로 나간 것의 기록을 본다: 연 주소, 검색어, 읽은 웹페이지, 승인받아 보낸 것. 사용자가 무엇이 밖으로 나갔는지 물을 때 쓴다.',
      { days: z.number().int().min(1).max(30).default(1).describe('오늘부터 며칠 치를 볼지') },
      async ({ days }) => local(() => outgoing.text(days) || '그동안 밖으로 나간 것이 없다.'),
    ),
    tool(
      'watch_me',
      '사용자가 직접 해 보이는 것을 지켜본다. 사용자가 "내가 하는 거 봐", "보여 줄게"처럼 해 보이겠다고 하면 on 으로 부르고, 다 했다고 하면 off 로 부른다. off 로 부르면 그동안 사용자가 누른 것과 화면이 바뀐 것의 기록이 돌아온다. 빠르게 흘러가는 일을 해 보였으면 누른 키와 때, 누르고 있던 길이, 누른 순간의 화면을 모은 기록 그림도 함께 온다. 지켜보는 동안에는 조작할 수 없다.',
      { on: z.boolean() },
      (args) => forward('watch_me', args),
    ),
    tool(
      'schedule',
      '정해진 때에 시작할 일을 걸어 둔다. "10분 뒤에", "3시에", "매일 아침 10시에"처럼 시작하는 때를 말했을 때 쓴다. 때가 되면 앱이 그 일을 당신에게 다시 시킨다. "10분 동안"처럼 끝나는 때를 말한 것은 이것이 아니라 keep 의 for_min 이다.',
      {
        what: z.string().min(2).max(300).describe('그때 할 일. 그때의 당신은 지금 대화를 모르므로, 누구에게 무엇을 어디에 어떻게 하는지 혼자 읽어도 알 수 있게 적는다'),
        after_min: z.number().min(0.1).max(60 * 24 * 30).optional().describe('지금부터 몇 분 뒤인지. "10분 뒤" 같은 말일 때'),
        at: z.string().optional().describe('시각으로 말했을 때. "HH:MM"(오늘, 이미 지났으면 내일) 이나 "YYYY-MM-DD HH:MM". [지금]의 시각을 기준으로 정한다'),
        repeat: z.enum(['none', 'daily', 'weekdays', 'weekly']).default('none'),
        level: z.enum(['exact', 'urgent', 'normal', 'idle']).describe('때가 됐는데 사용자가 맥을 쓰는 중일 때 어떻게 할지. normal: 알리고 손을 뗄 때까지 기다린다(대부분). urgent: 늦으면 뜻이 없어지는 일. 알리고 지금 할지 묻는다. idle: 언제 해도 되는 일. 알리지 않고 자리가 빌 때 한다. exact: 쓰는 중이어도 그 시각에 시작해 화면을 가져간다. 사용자가 "정각에 꼭", "내가 뭘 하고 있든"처럼 직접 말했을 때만 고르고, 당신의 판단으로는 고르지 않는다'),
        allowed: z.string().max(300).optional().describe('그 일에 보내기, 지우기, 값 치르기, 모아 둔 것 쓰기처럼 되돌릴 수 없는 동작이 들어 있고 사용자가 지금 그것을 시킨 것이면: 허락된 범위를 좁게 적는다(누구에게, 무엇을, 얼마까지). 그때 사용자가 자리에 없어도 이 범위 안에서는 실행된다'),
      },
      async ({ what, after_min, at, repeat, level, allowed }) => local(() => {
        if ((after_min === undefined) === (at === undefined)) throw new Error('after_min 과 at 가운데 하나만 적는다.')
        const when = after_min !== undefined ? Date.now() + after_min * 60_000 : schedule.parseAt(at!)
        if (when < Date.now() - 1000) throw new Error('이미 지난 때다.')
        const e = schedule.add(what, when, repeat, level, allowed ?? '')
        work.record(`일정을 걺: ${schedule.line(e)}`)
        return `걸어 두었다. 사용자에게 언제, 무엇을, 어느 단계로 걸었는지 한 문장으로 되말한다.\n${schedule.line(e)}`
      }),
    ),
    tool(
      'schedules',
      '걸어 둔 일정을 모두 본다. 사용자가 일정을 묻거나, 고치거나 지울 일정의 번호를 찾을 때 쓴다.',
      {},
      async () => local(() => schedule.text() || '걸어 둔 일정이 없다.'),
    ),
    tool(
      'reschedule',
      '걸어 둔 일정을 고친다. 번호는 schedules 로 찾는다.',
      {
        id: z.number().int(),
        how: z.enum(['cancel', 'skip_once', 'now', 'change']).describe('cancel: 없앤다. skip_once: 이번 한 번만 건너뛴다. now: 기다리던 것을 지금 시작한다. change: 아래 적은 것만 바꾼다'),
        what: z.string().max(300).optional(),
        at: z.string().optional().describe('"HH:MM" 이나 "YYYY-MM-DD HH:MM"'),
        repeat: z.enum(['none', 'daily', 'weekdays', 'weekly']).optional(),
        level: z.enum(['exact', 'urgent', 'normal', 'idle']).optional().describe('exact 는 사용자가 직접 말했을 때만'),
        allowed: z.string().max(300).optional(),
      },
      async ({ id, how, what, at, repeat, level, allowed }) => local(() => {
        if (how === 'cancel') return `없앴다: ${schedule.line(schedule.remove(id))}`
        if (how === 'skip_once') {
          const e = schedule.skip(id)
          return e ? `이번은 건너뛴다. 다음: ${schedule.line(e)}` : '한 번뿐인 일정이라 없앴다.'
        }
        if (how === 'now') {
          schedule.now(id)
          return '지금 답을 마치면 앱이 곧바로 그 일을 시킨다. 여기서 직접 하지 않는다.'
        }
        const e = schedule.change(id, { ...(what && { what }), ...(at && { at: schedule.parseAt(at) }), ...(repeat && { repeat }), ...(level && { level }), ...(allowed !== undefined && { allowed }) })
        return `고쳤다: ${schedule.line(e)}`
      }),
    ),
    tool(
      'todo',
      '[할 일 목록]을 고친다. 둘 이상의 일이 겹쳤을 때 순서를 정하고, 끝낸 일을 표시한다.',
      {
        items: z.array(z.object({
          id: z.number().int().optional().describe('고칠 일의 번호. 새로 적을 때는 비운다'),
          what: z.string().min(2).max(200).optional().describe('무엇을 하는 일인지. 새로 적을 때는 꼭 쓴다'),
          state: z.enum(['now', 'later', 'paused', 'done', 'failed', 'cancelled']),
          note: z.string().max(200).optional().describe('어디까지 했고 무엇이 남았는지'),
        })).min(1).max(10),
      },
      async ({ items }) => {
        // 계속하는 일을 끝내는 것은 되돌리기 어렵다. 사용자가 정말 그만두라고 했는지 감독에게 뜻을 묻는다.
        const goal = todos.keeping()
        const ends = goal && items.some((i) => i.id === goal.id && i.state !== 'failed')
        const stop = ends ? await work.yesNo(`비서가 계속하는 일 "${goal.what}" 전체를 끝내려 한다. 사용자의 말은 이 일 전체를 그만두라는 뜻인가? 하는 방법이나 순서, 대상을 바꾸라는 뜻이면 아니오다.`) : true
        return local(() => {
          // 감독이 두 번 물어도 답하지 못했으면 끝내게 둔다. 사용자가 정말 그만두라고 했는데 계속하는 쪽이 더 위험하다.
          if (stop === false) throw new Error('감독이 보기에 사용자의 말은 전체를 그만두라는 뜻이 아니다. 계속하는 일은 그대로 두고, 바뀐 지시는 keep 의 order 에 적어 그 말대로 계속한다.')
          for (const { id, what, state, note } of items) {
            if (id !== undefined) todos.set(id, { state, ...(what && { what }), ...(note !== undefined && { note }) })
            else if (what) todos.add(what, state, { note: note ?? '' })
            else throw new Error('새로 적을 일에는 what 이 있어야 한다.')
          }
          work.record(`할 일 목록을 고침: ${items.map((i) => `${i.what ?? i.id} ${i.state}`).join(', ')}`)
          return todos.text()
        })
      },
    ),
    tool(
      'consult',
      '깊이 생각하는 감독에게 묻는다. 감독은 지금 화면과 이번에 한 일을 보고, 필요하면 직접 조사해서, 사용자가 정말 바라는 것과 그것을 가장 잘하는 방법을 알려 준다. 뜻이 여러 가지일 수 있는 말, 처음 해 보는 일, 요령에 따라 결과가 달라지는 일, 해 본 방법이 통하지 않을 때 쓴다. 결과가 뻔한 일에는 쓰지 않는다.',
      {
        question: z.string().min(2).max(600).describe('무엇을 알고 싶은지'),
        tried: z.array(z.object({
          how: z.string().min(2).max(160).describe('해 본 방법'),
          short: z.string().min(2).max(160).describe('얼마나 모자랐는지. 화면에서 읽은 수치나 모습'),
        })).max(10).optional().describe('막혀서 물을 때: 해 본 방법들과 그때마다 모자란 정도. 감독이 방법 문제인지, 지금은 불가능한지, 이 도구로는 불가능한지 판정한다'),
      },
      async ({ question, tried }) => ({ content: [{ type: 'text' as const, text: await work.consult(question, tried ?? []) }] }),
    ),
    tool(
      'learn',
      '프로그램의 노트에 배운 것을 적거나 고친다. 다음에 그 프로그램이 앞에 나오면 앱이 노트를 자동으로 보여 준다.',
      {
        app: z.string().min(1).max(60).describe('화면에 나온 앞쪽 앱 이름 그대로. 웹 서비스면 그 서비스 이름'),
        add: z.array(z.object({
          kind: z.enum(notes.KINDS).describe(notes.KIND_HELP),
          text: z.string().min(2).max(240).describe(notes.TEXT_HELP),
        })).max(12).default([]),
        remove: z.array(z.number().int()).max(80).default([]).describe('틀렸거나 합친 줄의 번호'),
        fresh: z.boolean().optional().describe('지금 앞에 있지 않은 프로그램의 노트를 처음 만들 때만 켠다'),
        stash: z.object({ title: z.string().min(2).max(80), lines: z.array(z.number().int()).min(1).max(30) }).optional().describe(notes.STASH_HELP),
      },
      async ({ app, add, remove, fresh, stash }) =>
        local(() => {
          const text = notes.learn(app, add, remove, fresh === true || notes.sameName(app, work.front()), stash)
          work.record(`노트에 적음(${app}): ${add.map((a) => a.text).join(' / ').slice(0, 200)}`)
          send({ t: 'step', text: `배운 것을 적었어요: ${app}` })
          return text
        }),
    ),
    tool(
      'read_note',
      '프로그램의 노트를 읽는다. 앞에 나와 있는 프로그램의 노트는 저절로 붙어 오니, 아직 열지 않은 프로그램의 것을 미리 볼 때 쓴다.',
      { app: z.string().min(1).max(60).describe('[노트가 있는 프로그램]에 적힌 이름 그대로') },
      async ({ app }) => local(() => notes.read(app) || `'${app}' 노트는 없다. 있는 노트: ${notes.names().join(', ') || '없음'}`),
    ),
    tool(
      'read_guide',
      '전에 익힌 사용법을 읽는다.',
      { id: z.string() },
      async ({ id }) =>
        local(() => {
          const text = guides.show(id)
          send({ t: 'step', text: '익혀 둔 사용법을 보는 중' })
          return text
        }),
    ),
    tool(
      'save_guide',
      '방금 찾아내서 성공한 사용법을 다음에 쓰도록 저장한다.',
      {
        app: z.string().min(1).max(40).describe('앱이나 웹 서비스 이름'),
        title: z.string().min(2).max(80).describe('무엇을 하는 방법인지'),
        steps: z.array(z.string().min(2).max(240)).min(1).max(30).describe('메뉴 경로, 단축키, 버튼 이름으로 적은 순서. 좌표와 요소 번호는 적지 않는다'),
        caution: z.string().max(600).optional().describe('실패했던 방법과 주의할 점'),
        source: z.string().max(200).optional().describe('참고한 웹 주소. 앱에서 직접 알아냈으면 비운다'),
        replaces: z.string().optional().describe('고쳐 쓸 기존 사용법의 id'),
      },
      async ({ replaces, ...draft }) =>
        local(() => {
          if (!acted) throw new Error('이번에 실제로 성공한 조작이 없어 저장하지 않았다.')
          const g = guides.save({ ...draft, caution: draft.caution ?? '', source: draft.source ?? '' }, replaces)
          send({ t: 'step', text: `사용법을 익혔어요: ${g.title}` })
          return `저장했다. id ${g.id}`
        }),
    ),
    tool(
      'report_guide',
      '읽은 사용법대로 해 본 결과를 기록한다.',
      { id: z.string(), worked: z.boolean() },
      async ({ id, worked }) => local(() => guides.report(id, worked)),
    ),
    tool(
      'forget_guide',
      '사용자가 잊으라고 한 사용법을 지운다.',
      { id: z.string() },
      async ({ id }) => local(() => guides.remove(id)),
    ),
    tool(
      'recall',
      '지난 30일 동안 시킨 말과 한 일, 열었던 앱과 파일과 주소의 기록을 찾는다.',
      {
        query: z.string().optional().describe('이 낱말들 중 하나라도 들어간 기록만'),
        date: z.string().regex(/^\d{4}-\d\d-\d\d$/).optional().describe('그날 기록만. 예: 2026-01-31'),
      },
      async ({ query, date }) =>
        local(() => {
          send({ t: 'step', text: '지난 기록을 찾는 중' })
          return history.search(query, date)
        }),
    ),
    tool(
      'forget_history',
      '사용자가 지우라고 한 작업 기록을 지운다. 되돌릴 수 없다.',
      {
        all: z.boolean().optional().describe('전부 지우라고 분명히 말했을 때만 true'),
        date: z.string().regex(/^\d{4}-\d\d-\d\d$/).optional().describe('그날 기록만'),
        query: z.string().min(2).optional().describe('이 글이 그대로 들어간 기록만. date 와 함께 주면 둘 다 맞는 것만'),
      },
      async ({ all, date, query }) =>
        local(() => {
          if (all) {
            history.clear()
            onForget(null)
            return '기록을 모두 지웠다.'
          }
          if (!date && !query) throw new Error('무엇을 지울지 정하지 않았다.')
          const match = (e: history.Entry) =>
            (!date || history.isOn(date)(e)) && (!query || `${e.said} ${e.did.join(' ')}`.toLowerCase().includes(query.toLowerCase()))
          const n = history.forget(match)
          onForget(match)
          return `${n}건을 지웠다.`
        }),
    ),
  ],
})

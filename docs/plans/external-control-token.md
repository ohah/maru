# 창 밖 프로그램의 Maru 제어(외부 제어 토큰)

상태: XC1·XC2 구현(2026-12-13, 한 PR). 계약은 [보안 §8.11](../control-plane-security.md)·[설정](../configuration.md) `control.external-access`·[컨트롤 플레인 §4a 중계](../control-plane.md)가 현재형으로 소유하고, 이 문서는 결정·설계 근거·검증을 남긴다.

## 요청과 결정

사용자 요청(2026-12-13): launchd 서비스처럼 **Maru 창 밖에서 실행된 프로그램**도 Maru에 탭을 열고 입력을 보낼 수 있게 한다.

| # | 요구 |
| --- | --- |
| 1 | 설정에 「외부 제어 허용」을 더한다. 기본은 꺼짐이다. |
| 2 | 켜면 `~/Library/Application Support/Maru/control-token` 파일을 만든다. 본인만 읽을 수 있고(0600), 앱을 켤 때마다 새 값으로 바꾼다. 끄면 파일을 지운다. |
| 3 | `maru control --stdio` 요청의 토큰이 맞으면 창 안에서 보낸 요청과 똑같이 모든 기능을 허용한다. |
| 4 | 토큰이 없거나 틀리면 지금처럼 창 안 프로그램만 허용한다. |
| 5 | 외부 요청은 누가 보냈는지(이름)와 무엇을 했는지 기록한다. |
| 6 | 보안 문서에 「같은 계정 프로그램은 토큰을 읽을 수 있다」는 한계를 적는다. |

사용자 결정(2026-12-13):

- **토큰은 외부 프로그램이 요청 프레임에 싣는다.** 외부 프로그램이 토큰 파일을 읽어 보낸다. 중계(`cli/control_relay.zig`)는 지금처럼 바이트만 옮기고
  파일을 읽지 않는다 — 토큰을 쓰겠다는 의도가 요청에 드러나야 한다.
- **pane이 필요한 op은 대상 명시를 요구한다.** 외부 요청에는 「부른 pane」이 없다. 맨 앞 창의 활성 pane을 추측하지 않고, 대상이 없으면 분명한
  오류로 거절한다.

이 요청은 [보안 §8.9](../control-plane-security.md) 「남는 것」의 「pane 밖·launchd 아래 데몬·다른 터미널은 균일 -32002」를 설정과 토큰으로
여는 새 결정이다. [보안 §8.7](../control-plane-security.md)의 「토큰을 새로 만들지 않는다」는 SSH 원격(SSH 인증이 곧 신원)의 결정이라 이번과
다르다 — 이번 토큰은 원격이 아니라 **같은 기계·같은 계정의 pane 밖 프로세스**를 위한 것이다. 구현 PR이 두 절에 이 구분을 적는다.

## 지금 구조(바꿀 자리)

- 연결 스레드(`control_server.zig` `serveConnection`)가 첫 프레임 `auth.self`(셀렉터·cap)를 읽은 직후 peer pid로 출처를 찾는다(`peerOrigin`, §8.4 1g).
  이어지는 `auth.grant` 알림은 요청 루프에서 cap으로 누적된다.
- 메인(`app_host_abi.zig` `resolveSelfOrigin`)이 요청마다 출처를 pane으로 바꿔 `PendingRequest.browser_pane`에 둔다. 인가는 이 값에 걸려 있다.
  - 자동화 op(`control_automation.prepare`)은 `verified_pane`이 없으면 unauthorized다. op 자체는 이미 「대상은 명시, 현재 포커스 암묵 사용 없음」이다.
  - `browser.*`는 (부른 pane, 대상 탭) grant가 필요하고(§8.9 전권은 디스패치 전에 넣는다), `browser.open`·다운로드는 부른 pane 자체가 대상이다.
  - `hub.*`·`agent.*`는 부른 pane이 역할(컨트롤러·감독자·에이전트 자기)의 증명이다.
  - 출력·캡처·이벤트 흐름은 조각마다 출처를 다시 본다(철회).
- 중계는 첫 `auth.self`를 직접 보낸다. 그래서 외부 프로그램이 자기 `auth.self`를 보내면 서버는 그것을 요청으로 읽는다.

## 설계

### 설정

`control.external-access`(불리언, 기본 `false`, 앱 전체). `src/config/theme.zig`의 다른 키처럼 `Meta`(토글 위젯)로 정의해 설정 화면에도 나온다.
Reload Config와 설정 화면 토글이 같은 전파 경로로 아래 토큰 수명을 움직인다.

### 토큰 파일

- **자리**: `~/Library/Application Support/maru/control-token`. 기존 앱 지원 디렉터리는 소문자 `maru`(workspace·hub 저장소)이고 APFS 기본은 대소문자를
  가리지 않아 요구의 `Maru`와 같은 자리다. 문서에는 `maru`로 적는다.
- **값**: 32바이트 CSPRNG를 소문자 hex 64자로, 끝에 개행 하나.
- **쓰기**: 같은 디렉터리에 `O_CREAT|O_EXCL`·0600으로 임시 파일을 만들어 쓰고 `rename`한다(중간 상태를 읽히지 않는다). 디렉터리가 없으면 0700으로 만든다.
  기존 파일이 링크거나 일반 파일이 아니면 지우고 새로 쓴다(링크를 따라 다른 파일을 덮지 않는다).
- **수명**: 앱 시작에서 설정이 켜져 있으면 새로 쓴다. 실행 중에 켜면 그때 쓰고, 끄면 파일을 지우고 메모리의 토큰을 무효로 한다. 정상 종료에서도
  지운다(작성자 결정 — 서버가 없으면 쓸모가 없고, 노출 시간을 줄인다).
- **세대**: 메모리에 `{token, generation}`을 둔다. 새로 쓰거나 무효로 할 때마다 generation이 오른다. 연결은 인증한 때의 generation을 들고, 요청마다
  현재 generation과 같을 때만 외부 권한을 쓴다 — 설정을 끄거나 앱이 토큰을 바꾸면 열린 연결의 권한도 곧 사라진다.

### wire: `auth.external`

중계가 첫 `auth.self`를 보내므로, 토큰은 그 뒤에 오는 **요청** `auth.external`로 받는다(`auth.grant`와 같은 자리, 다만 응답이 있다).

```json
{"jsonrpc":"2.0","id":1,"method":"auth.external","params":{"token":"<64 hex>","client":"my-launchd-service"}}
```

- 연결 스레드가 처리한다(메인에 가지 않는다). 토큰 비교는 상수 시간(`std.crypto.timing_safe.eql`)이다.
- 맞으면 `{"external":true}`를 답하고 연결에 `{generation, client, peer}`를 기록한다. 이후 그 연결의 요청에 실린다.
- 설정이 꺼졌거나 토큰이 없거나 틀리면 기존과 같은 균일 unauthorized(-32002)를 답하고 연결 상태는 그대로다(요구 4). 꺼진 상태와 틀린 토큰을 가르지
  않는다(설정 상태 oracle을 만들지 않는다).
- `client`는 자기 신고(최대 64바이트, 제어 문자 불가)이고 권한을 만들지 않는다 — 기록용이다.
- 같은 연결에서 두 번 보내면 마지막 성공이 이긴다.

### 인가

외부 권한이 유효한 요청은 「출처가 확인된 호출자」로 취급하되, **부른 pane은 없다** — 그 자리(`PendingRequest.browser_pane`)에 예약 번호
`control_external_token.caller_id`(2^53−1, surface 번호와 겹치지 않고 JSON 안전 정수)를 넣는다. 세대 확인은 `resolveSelfOrigin` 이 하므로 요청마다·흐름의
조각마다 하던 기존 재확인이 그대로 외부 권한의 철회 확인이 된다(출력 흐름과 업로드 직전 확인은 peer 출처 대신 세대를 본다). op 무리별 규칙:

| op 무리 | 외부 호출자 |
| --- | --- |
| metadata(`sessions.*` 등)·`lsp.trust.*` | 지금의 셀렉터 없는 연결과 같다(전체). |
| 자동화 op(대상 명시 — 탭·창·pane 만들기, 입력, 크기 등) | 허용. `prepare`의 게이트가 외부 권한도 받는다. 대상은 이미 요청에 명시된다. |
| 대상 탭이 있는 `browser.*`(`params.id`) | 허용. grant의 pane은 **그 탭이 속한 pane**이다(대상 명시). |
| 대상 탭이 없는 `browser.open`·`browser.downloads`·`browser.download` | 요청에 `pane`(살아 있는 터미널 surface id)을 명시해야 한다. 없거나 탭·없는 id 면 -32602(「External caller must name a live terminal pane in params.pane」). |
| `hub.*` | 요청에 `window` 를 명시해야 한다(없으면 -32602 `ExternalCallerMustNameWindow`) — hub 는 부른 pane 으로 창을 찾기 때문이다. 명시하면 hub 가 **에이전트가 아닌 사람의 조작**으로 다룬다(`actor` 없음 — `cancelFromUser` 등). 컨트롤러·감독자 전용 op(`hub.submit`·`hub.complete`)은 hub 의 `binding` 이 그대로 막는다. `window` 칸이 없는 op 은 외부에서 닿지 않는다. |
| `agent.*` | 거절(-32002 `ExternalCallerIsNotAPaneAgent`) — 에이전트끼리의 메시지라 부른 pane·pid 가 신원이다. |
| 출력·캡처·이벤트 흐름 | 허용. 조각마다 외부 권한(generation)을 다시 확인해 꺼지면 끊는다. |

창 안 호출자의 동작은 바뀌지 않는다. `pane` 매개변수는 외부 연결에서만 받고, 창 안 호출자가 대면 무시하지 않고 -32602로 거절한다(창 안의 대상은
지금처럼 부른 pane이다 — 두 기준이 섞이지 않게).

### 기록(요구 5)

- 자리: `~/Library/Logs/maru/control-external.log`(0600, 1 MiB를 넘으면 `.1`로 하나 돌린다). macOS 관례대로 Console.app에서 열린다.
- `auth.external` 성공·실패와 외부 권한으로 처리한 요청마다 한 줄: 시각, 연결 번호, `client`(신고), peer pid와 프로세스 이름, 그 부모 pid와 이름(중계를
  거치면 peer는 `maru`이고 실제 프로그램은 부모다), method, 대상 id(`id`·`window`·`pane`), 결과(성공 또는 오류 코드).
- **params 본문은 적지 않는다** — 보낸 입력(비밀번호·명령)과 페이지 스크립트가 로그에 남지 않게.

### 보안 문서(요구 6)

구현 PR이 보안 문서에 새 절을 둔다: 같은 계정의 어떤 프로그램이든 토큰 파일을 읽어 전권을 얻는다(0600은 다른 계정만 막는다). 설정을 켜는 것은
「이 계정의 모든 프로그램에 창 안과 같은 힘을 준다」는 뜻이다. 토큰은 앱 실행마다 바뀌고 끄면 사라지는 것이 전부다. §8.9 「남는 것」의 「pane 밖은
-32002」는 「설정이 꺼졌거나 토큰이 없을 때」로 고친다.

## 조각

| 조각 | 내용 | 검증 |
| --- | --- | --- |
| XC1 | 설정 키·토큰 파일 수명·세대 | 0600·원자적 쓰기·링크 거부, 시작마다 새 값, 끄면 삭제, 종료 삭제, 세대 증가 |
| XC2 | `auth.external`·인가·기록·계약 문서(보안·프로토콜·설정) | 맞는 토큰=전권, 틀림·없음·꺼짐=-32002 균일, 끈 뒤 열린 연결 철회, pane 없는 op 오류, 기록에 params 없음, 실제 앱에서 pane 밖 프로세스(`launchctl`/`setsid` 분리)로 탭 열기·입력 |

**한 PR 로 냈다**(작성자 결정): XC1 만 머지하면 켜도 쓸 길이 없는 설정이 main 에 남고, 설정 문서(현재형 계약)에 「아직 쓸 수 없다」를 적어야 한다.
문서 검사기도 설정 행이 가리키는 §8.11 이 같은 커밋에 있기를 요구한다.

## 검증 계획

- 판정자는 순수 부분(토큰 비교·세대·op 무리 규칙·기록 줄 형식)을 L2에서, 파일 수명을 임시 HOME에서 잰다.
- 실제 앱 E2E: 격리 HOME 앱을 띄우고 pane 밖에서(터미널 세션이 없는 분리 프로세스) `maru control --stdio`에 `auth.external`을 보내 탭을 열고
  입력을 보낸 뒤 화면 캡처로 확인한다. 같은 절차를 틀린 토큰·설정 끔·실행 중 끄기로 반복한다.
- 대조군: 창 안 pane의 CLI는 토큰 없이 지금과 같이 동작한다.

## 범위 밖

- 원격(다른 기계) 제어 — §8.7·[컨트롤 플레인 §4a](../control-plane.md)가 소유한다.
- 다른 계정의 접근 — 소켓 권한과 peer-cred(같은 uid)가 그대로 막는다.
- 토큰을 사람이 보는 UI(복사 버튼 등) — 파일이 단일 출처다.

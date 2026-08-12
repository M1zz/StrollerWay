# 열고 돌리기

**필요 환경:** Xcode 16 이상 (프로젝트가 file-system synchronized group을 씁니다), iOS 17 이상

```
open StrollerWay.xcodeproj
```

`StrollerWay/` 폴더가 통째로 동기화 그룹이라, 파일을 추가하면 Xcode가 자동으로 타겟에 넣습니다. 별도로 "Add to target" 할 필요 없어요.

---

## 1단계 — 시뮬레이터에서 바로 확인 (설정 0개)

그냥 ⌘R 하면 빌드되고 실행됩니다. 지도가 뜨고, 기록 화면도 열립니다.

다만 CloudKit이 아직 연결 안 돼 있어서 **"이 기기에만 저장되는 모드" 배너가 뜨고 기록은 기기에만 남습니다**. 앱이 죽지는 않아요 — 서명에 iCloud 컨테이너 권한이 없으면 `CloudKitService`가 `CKContainer`를 아예 만들지 않고, `SyncCoordinator`가 이걸 정상 상태로 다룹니다.

> `CKContainer(identifier:)`는 해당 컨테이너 권한이 없으면 **에러가 아니라 트랩**입니다(catch 불가). 그래서 `AppEntitlements`가 실행 파일의 코드 서명에 박힌 엔타이틀먼트를 먼저 읽고, 권한이 있을 때만 컨테이너를 만듭니다.

시뮬레이터에서 걷기 기록을 테스트하려면 **Features → Location → City Run**을 켜세요. 실제 GPS 궤적이 흘러들어옵니다. 단, 기압계는 시뮬레이터에 없으니 경사도는 실기기에서만 나옵니다.

---

## 2단계 — CloudKit 연결 (공유 기능을 켜려면)

### 2-1. 번들 ID 바꾸기

지금 값은 자리표시자입니다.

- 타겟 → Signing & Capabilities → **Bundle Identifier**를 본인 것으로 (예: `com.leeo.strollerway`)
- **Team** 선택

### 2-2. iCloud 역량 추가

같은 화면에서 **+ Capability → iCloud** → **CloudKit** 체크 → 컨테이너 **+** 로 새로 생성.

`StrollerWay/StrollerWay.entitlements`가 이미 빌드 설정(`CODE_SIGN_ENTITLEMENTS`)에 연결돼 있습니다. Team을 고르기 전까지는 서명에 실제로 반영되지 않고, 그동안 앱은 로컬 전용 모드로 돕니다.

### 2-3. 컨테이너 ID 맞추기

`CloudKitService.swift` 상단:

```swift
static let containerID = "iCloud.club.strollerway"
```

2-2에서 만든 컨테이너 ID로 바꾸세요. **여기가 안 맞으면 조용히 실패합니다** — 크래시도 에러도 없이 그냥 결과가 0건으로 나옵니다.

### 2-4. 스키마 만들기

[CloudKit Console](https://icloud.developer.apple.com/dashboard/) → 본인 컨테이너 → **Schema**.

`README.md`의 2번 항목에 레코드 타입·필드·인덱스가 표로 정리돼 있습니다. 그대로 만드세요.

**인덱스를 반드시 수동으로 켜야 합니다.** CloudKit은 인덱스 없는 필드로 쿼리하면 런타임에 실패하고, 실패 메시지가 원인을 잘 안 알려줍니다. 최소한 이 넷:

- `Segment.center` → Queryable + Sortable
- `Segment.isCurrent` → Queryable
- `Segment.parentRecordName` → Queryable
- `Feedback.center` → Queryable
- `Blockage.at` → Queryable + Sortable
- `BlockageVote.at` → Queryable
- `BlockageVote.blockageRecordName` → Queryable

스키마를 안 만들고 첫 레코드를 저장하면 개발 환경에서는 필드가 자동 생성되지만, **인덱스는 자동 생성되지 않습니다.** 그래서 "저장은 되는데 조회가 안 되는" 상태에 빠지기 쉬워요.

### 2-5. Security Roles

Schema → Security Roles:

| Role | Segment | Feedback | Blockage | BlockageVote | Report |
|---|---|---|---|---|---|
| World | Read | Read | Read | Read | — |
| Authenticated | Read, Create | Read, Create | Read, Create | Read, Create | Create |
| Creator | Read, Write | Read, Write | Read, Write | Read, Write | Read, Write |

로그인 안 한 사람도 지도는 보게, 기여는 iCloud 계정이 있어야 하게 만드는 설정입니다.

### 2-6. 배포

개발 중에는 Development 환경에 쌓입니다. 출시 전에 CloudKit Console에서 **Deploy Schema to Production**을 눌러야 합니다. 안 하면 App Store 빌드에서 데이터가 아예 안 보입니다.

---

## 3단계 — 실기기 테스트

기압계 경사 측정은 실기기 전용입니다. 확인하는 법:

1. 경사가 확실한 데를 고르세요 (지하철역 출구 램프, 언덕길)
2. 기록 시작 → 끝까지 걷기 → 완료
3. 태깅 화면 "최대 경사"에 값이 뜨는지 확인

`CMAltimeter.isRelativeAltitudeAvailable()`이 false면 값 없이 넘어갑니다 (iPhone 6 이상은 다 있습니다).

백그라운드 기록은 화면을 끄고 계속 걸어본 뒤, 다시 켰을 때 궤적이 이어져 있는지로 확인하세요.

---

## 빌드가 안 될 때

**"Cannot find type 'LocalSegment'"** — Xcode 15로 열었을 가능성. 동기화 그룹이 인식 안 돼서 파일이 타겟에 안 들어갑니다. Xcode 16 이상 필요.

**서명 오류** — Team 미선택. Signing & Capabilities에서 개인 팀이라도 고르면 시뮬레이터 빌드는 통과합니다.

**"An App ID with identifier ... is not available"** — 번들 ID가 이미 누가 쓰는 값. 2-1로 돌아가서 본인 역도메인으로 바꾸세요.

**기록 시작을 누르면 앱이 죽을 때** — `UIBackgroundModes`에 `location`이 빠진 것. 이 키는 **빌드 설정으로 못 넣습니다**(`INFOPLIST_KEY_UIBackgroundModes`는 존재하지 않아 조용히 무시됨). 루트의 `Info.plist`가 이 키 하나만 담당하고 나머지는 계속 자동 생성됩니다 — 지우지 마세요.

---

## 출시 전 체크리스트

`README.md` 8번(App Store Guideline 1.2)을 그대로 따라가되, 코드에 이미 들어있는 것과 아직 남은 것을 구분하면:

- [x] 신고 — 구현됨
- [x] 사용자 차단 — 구현됨
- [x] 부적절 콘텐츠 최소화 — 자유 텍스트를 줄이고 구조화된 태그 위주로 설계됨
- [ ] **지원 연락처** — App Store Connect 지원 URL, 앱 내 문의 경로
- [ ] **개인정보처리방침** — "iCloud 익명 사용자 ID 외 개인정보 미수집" 명시
- [ ] **Background location 사유서** — 심사에서 물어봅니다. "사용자가 유모차를 밀며 걷는 동안 화면을 끈 상태로도 경로 기록이 끊기지 않아야 함"
- [ ] CloudKit 스키마 Production 배포 (2-6)

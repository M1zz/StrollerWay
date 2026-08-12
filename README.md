# 유모차길 (StrollerWay)

서울에서 시작하는, 걸어서 만드는 유모차 경로 지도.
서버 없음 · 모두가 기록하고 · 모두가 고칠 수 있음.

---

## 1. 왜 CloudKit Public Database인가

"서버 없이" + "다른 사람이 올린 걸 볼 수 있게"는 보통 양립하지 않습니다. 둘을 동시에 만족시키는 건 사실상 CloudKit Public DB 하나뿐입니다.

| | CloudKit Public DB | Firebase | 직접 서버 |
|---|---|---|---|
| 운영 부담 | **없음** | 콘솔 관리 | 배포·패치·모니터링 |
| 로그인 UI | **불필요** (iCloud 무음 인증) | 필요 | 필요 |
| 비용 | **사용자 수에 따라 무료 쿼터 증가** | 사용량 과금 | 고정비 |
| 개인정보 처리 | Apple 계정, 앱은 익명 ID만 봄 | 직접 수집·보관 | 직접 수집·보관 |
| 제약 | **iOS/macOS 전용, 서버 로직 없음** | — | — |

받아들여야 할 대가는 명확합니다: **안드로이드가 없고, 서버에서 도는 로직이 없습니다.** 그래서 이 앱의 모든 규칙은 코드가 아니라 **데이터 모양**으로 강제됩니다. 예를 들어 "편집 충돌 해결"은 서버 트랜잭션이 아니라 버전 체인으로 풉니다.

무료 쿼터는 앱의 활성 사용자 수에 비례해 늘어납니다. 커뮤니티 지도가 커진다고 개인 개발자가 파산할 구조가 아니에요.

---

## 2. CloudKit 스키마

CloudKit Console → Schema에서 아래를 만들고, **인덱스는 반드시 수동으로 켜야 합니다.** 이걸 빠뜨리면 쿼리가 런타임에 조용히 실패합니다 (가장 흔한 CloudKit 사고).

### Record Type: `Segment`

| 필드 | 타입 | 인덱스 |
|---|---|---|
| `coords` | Bytes | — |
| `center` | Location | **Queryable + Sortable** |
| `passability` | String | Queryable |
| `barriers` | String List | — |
| `note` | String | — |
| `photos` | Asset List | — |
| `lengthMeters` | Double | — |
| `maxGradePercent` | Double | — |
| `version` | Int64 | Queryable |
| `parentRecordName` | String | **Queryable** |
| `isCurrent` | Int64 | **Queryable** |
| `city` | String | Queryable |

시스템 필드 `recordName`도 Queryable로 켜세요.

### Record Type: `Feedback`

| 필드 | 타입 | 인덱스 |
|---|---|---|
| `segmentRecordName` | String | **Queryable** |
| `kind` | String | Queryable |
| `suggestion` | String | — |
| `proposedPassability` | String | — |
| `proposedBarriers` | String List | — |
| `center` | Location | **Queryable** |
| `appliedInVersionRecordName` | String | — |

`Feedback`이 `center`를 따로 들고 있는 이유: 지도 한 화면을 그릴 때 세그먼트마다 피드백을 따로 조회하면 N번 왕복이 됩니다. 영역 단위로 한 번에 받아 클라이언트에서 집계합니다.

### Record Type: `Blockage`

유모차가 아예 못 지나가는 **한 지점**과, 돌아가는 길.

| 필드 | 타입 | 인덱스 |
|---|---|---|
| `at` | Location | **Queryable + Sortable** |
| `placeName` | String | — |
| `barriers` | String List | — |
| `stepCount` | Int64 | — |
| `note` | String | — |
| `photos` | Asset List | — |
| `detour` | Location | — |
| `detourMinutes` | Int64 | — |
| `detourNote` | String | — |
| `city` | String | Queryable |

`Segment`와 따로인 이유: 세그먼트는 GPS를 켜고 **걸어서** 남기는 선이고, 블로키지는 못 가서 **멈춰 선** 점입니다. 출구 앞 계단 12칸을 기록하려고 궤적을 걸을 사람은 없습니다.

`detour`가 핵심입니다. "계단 있음"은 불평이고, "이 계단, 그리고 두 출구 건너 엘리베이터로 5분"은 길 안내입니다.

`placeName`은 자유 입력이지만, 앱이 150m 안의 지하철 출입구를 **거리와 함께** 제안합니다 (`StationExits`, `Resources/seoul_station_exits.json`, 2,194개). 조용히 갖다 붙이지 않는 이유: 잘못 붙은 이름은 다음 사람을 6차선 건너로 보냅니다. 20m인지 120m인지는 그 자리에 선 사람만 압니다.

### Record Type: `BlockageVote`

| 필드 | 타입 | 인덱스 |
|---|---|---|
| `blockageRecordName` | String | **Queryable** |
| `kind` | String | Queryable |
| `note` | String | — |
| `at` | Location | **Queryable** |

`stillThere` / `resolved` 둘뿐입니다. 막힘은 현장에서 예/아니오로 끝나는 사실이고, 비싼 건 등급을 매기는 게 아니라 **아직도 그런지 아는 것**입니다. 경사로는 생기고 공사는 끝나서, 6개월 넘게 아무도 확인 안 한 제보는 지도에서 흐리게 표시됩니다.

`Feedback`과 같은 이유로 `at`을 따로 듭니다 — 핀마다 조회하면 N번 왕복입니다.

### Record Type: `Report`
`target` (String), `reason` (String), `reportedAt` (Date/Time)

### Security Roles
- **World**: `Segment`, `Feedback`, `Blockage`, `BlockageVote` → Read
- **Authenticated**: `Segment`, `Feedback`, `Blockage`, `BlockageVote`, `Report` → Create
- **Creator**: 자기 레코드만 Write

로그인 안 한 사람도 지도는 볼 수 있고, 기여하려면 iCloud 계정이 필요합니다.

---

## 3. 편집 모델 — 덮어쓰지 않는다

누구나 남의 기록을 고칠 수 있어야 하지만, 그게 파괴적이면 안 됩니다.

```
v1 (recordName: A, parent: nil,  isCurrent: 0)   ← 원본, 살아있음
v2 (recordName: B, parent: A,    isCurrent: 0)
v3 (recordName: C, parent: A,    isCurrent: 1)   ← 지금 지도에 보이는 것
```

- 수정 = 새 레코드 추가 + 부모의 `isCurrent`를 0으로
- CloudKit 기본 권한상 **남의 레코드는 demote할 수 없습니다.** 그래서 실패를 허용하고, 클라이언트가 같은 체인에서 `version`이 가장 큰 걸 보여주는 방식으로 이중 방어합니다
- 악의적 편집도 데이터 손실이 아니라 **되돌리기 한 번**입니다

이게 서버 없이 오픈 편집을 굴릴 수 있는 유일한 방법이에요.

---

## 4. 신뢰 표시

- 확인 2명 미만 → **점선**, "아직 확인이 더 필요해요"
- 확인 2명 이상 → **실선 굵게**, 체크 뱃지
- 개선 제안 있음 → 핸들에 느낌표

모더레이터 없이 신선도를 표현하는 장치입니다. "누가 맞나"를 판정하지 않고 "얼마나 확인됐나"만 보여줍니다.

---

## 5. 차별점: 기압계 경사 측정

`CMAltimeter`의 상대 고도는 약 10cm 정밀도입니다. GPS 고도는 이 용도로 쓸 수 없어요. 15m 슬라이딩 윈도우에서 최악 경사를 뽑습니다.

**8%가 임계값입니다.** 국내 경사로 기준이 대략 1/18(5.6%)이고, 짐 실린 유모차는 8%부터 확실히 버겁습니다.

책상에서 만든 어떤 데이터셋도 이 값을 줄 수 없습니다. 이게 "직접 걸어서 만든다"의 실질적 가치예요.

---

## 6. 콜드 스타트 — 첫날 빈 지도 문제

앞서 조사한 공공데이터로 시드 레이어를 깝니다.

1. **전국횡단보도표준데이터**에서 서울시만 필터 → `보도턱낮춤여부 == N`인 횡단보도를 `curbNoRamp` 후보로 표시
2. **전국장애인편의시설표준데이터**에서 경사로·승강기 보유 시설 → 목적지 레이어
3. 시드 데이터는 **회색 반투명**으로 그려서 "아직 아무도 안 걸어본 곳"임을 명확히 하고, 걸어서 확인하면 컬러로 승격

`ExportService`와 반대 방향의 임포터 하나만 더 쓰면 됩니다. 시드는 CloudKit에 올리지 말고 앱 번들에 GeoJSON으로 넣으세요 — 정적이고, 오프라인에서 되고, 쿼터를 안 씁니다.

---

## 7. 서울부터

`GeoUtils.seoulBounds`로 게이팅합니다. 서울 밖에서도 **기록은 됩니다** — 저장되고 업로드되지만 지도에서 홍보하지 않을 뿐입니다. 나중에 확장할 때 이미 데이터가 쌓여 있게 됩니다.

동네 하나(예: 성수동, 연남동)부터 100% 채우는 게 서울 전체를 5% 채우는 것보다 훨씬 낫습니다. 밀도가 없으면 아무도 안 씁니다.

---

## 8. App Store 심사 — Guideline 1.2 (UGC)

EULA·Restore Purchases로 리젝 겪으셨으니 이번엔 미리. **사용자 생성 콘텐츠 앱은 아래 4가지가 전부 있어야 합니다:**

- [x] 신고 기능 — `SegmentDetailScreen`의 신고 메뉴
- [x] 사용자 차단 — `SyncCoordinator.block(authorID:)`
- [x] 부적절 콘텐츠 필터링 — 자유 텍스트 최소화 (구조화된 태그 위주), 신고 시 24시간 내 조치 명시
- [ ] **연락처 공개** — App Store Connect 지원 URL + 앱 내 문의 경로

추가로:
- 위치 권한 문구 3종 (`NSLocationWhenInUseUsageDescription`, `NSLocationAlwaysAndWhenInUseUsageDescription`, `NSMotionUsageDescription`)
- Background Modes → Location updates (심사에서 **왜 필요한지** 물어봅니다: "사용자가 유모차를 밀며 걷는 동안 화면을 끄고도 경로를 기록해야 함")
- 개인정보처리방침에 "iCloud 익명 사용자 ID 외 개인정보를 수집하지 않음" 명시

---

## 9. 내가 못 하게 되어도 굴러가게

이게 요청의 핵심이었죠. 세 겹으로 보장합니다.

**1) 운영할 것이 없다** — 서버가 없으니 방치해도 죽지 않습니다. Apple이 인프라를 돌립니다.

**2) 데이터가 잠기지 않는다** — `ExportService`가 **OSM 태그 호환 GeoJSON**을 뱉습니다. `wheelchair=limited`, `kerb=raised`, `incline=8.2%` 같은 실제 OSM 키를 씁니다. 이 파일은 OSM에 올릴 수도, 다른 개발자에게 넘길 수도, 구청에 제출할 수도 있습니다. 이 버튼은 v1에 넣으세요. "나중에"가 아니라.

**3) 편집권이 특정인에게 없다** — 개선 제안은 원작자만이 아니라 **누구나** 반영할 수 있게 되어 있습니다 (`proposalsSection`의 "이 제안대로 반영하기"). 오늘 그 길을 걷는 사람의 것입니다.

라이선스는 **ODbL**을 권합니다. OSM과 같은 라이선스라 나중에 업스트림으로 기여하기 쉽고, 누가 가져가도 다시 공개해야 합니다.

---

## 10. 파일 구조

```
Sources/
  StrollerWayApp.swift      앱 진입점, SwiftData 컨테이너
  Models.swift              도메인 enum + 로컬 저장 모델
  GeoUtils.swift            RDP 단순화, 경사 계산, GPS 필터, 서울 경계
  WalkRecorder.swift        CLLocationManager + CMAltimeter
  CloudKitService.swift     Public DB 전부 — 사실상의 백엔드
  SyncCoordinator.swift     오프라인 우선 아웃박스 + 다운로드
  ExportService.swift       GeoJSON / OSM 태그 내보내기
  Views/
    MapScreen.swift         지도, 신뢰도별 렌더링
    RecordingScreen.swift   걸으며 기록 + 태깅
    SegmentDetailScreen.swift  피드백 · 개선 제안 · 편집 · 히스토리
```

번들 ID와 `CloudKitService`의 컨테이너 식별자 (`iCloud.club.strollerway`)를 본인 것으로 바꾸세요.

---

## 11. 다음에 손댈 것

1. **사진** — `photos` 필드는 스키마에 있지만 UI가 아직 없습니다. 계단 사진 한 장이 태그 열 개보다 설득력 있어요
2. **시드 임포터** — 6번 항목
3. **경로 탐색** — 밀도가 충분해질 때까지 미루세요. 구간 데이터가 성긴 상태의 라우팅은 신뢰를 깎습니다
4. **Live Activity** — 기록 중 잠금화면 표시. 배터리 걱정을 줄여주고 재기록률을 올립니다

## 데이터 출처 · 라이선스

`StrollerWay/Resources/`의 바이너리는 모두 공개 데이터에서 파생됐고, 재생성 스크립트가 `Tools/`에 있습니다.

| 산출물 | 원본 | 라이선스 |
|---|---|---|
| `seoul_slope_roads.bin` | 서울 1/5,000 등고선·표고점 + OpenStreetMap 도로망 | 공공누리 1유형 + **ODbL** |
| `seoul_route_graph.bin` | 위와 동일 | 공공누리 1유형 + **ODbL** |
| `seoul_station_exits.json` | OpenStreetMap 지하철 출입구 | **ODbL** |

OpenStreetMap 파생물이므로 **© OpenStreetMap contributors**를 표기해야 하며, 배포 시 ODbL을 따릅니다. 원본 추출본은 [geofabrik.de](https://download.geofabrik.de/asia/south-korea.html)에서 받습니다 (`data/`는 용량 때문에 커밋하지 않습니다 — `data/seoul/README.md` 참고).


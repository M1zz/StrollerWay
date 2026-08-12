# 서울 지형 원본 데이터

경사도를 계산하기 위한 원본입니다. zip 자체는 커밋하지 않습니다(.gitignore) — 여기 적힌 대로 다시 받을 수 있습니다.

## 받은 것

| 파일 | 내용 | 크기 | 기준일 |
|---|---|---|---|
| `seoul_contour.zip` | 등고선 + 표고점 | 44 MB | 2025-03-18 |
| `seoul_slope.zip` | 같은 종류, 이전 판 | 99 MB | 2022-06-03 |

`seoul_contour.zip`이 최신입니다. `seoul_slope.zip`은 이름과 달리 경사도 래스터가 아니라 동일한 등고선·표고점의 구판이라, 비교가 필요할 때만 쓰세요.

출처: [서울 열린데이터광장 — 서울시 경사도 (OA-22241)](https://data.seoul.go.kr/dataList/OA-22241/F/1/datasetView.do)
원자료: 국토지리정보원 2023년 기준 1/5,000 수치지형도
라이선스: 공공누리 제1유형 — **출처표시 필수**, 상업이용·변형 허용

## 내용물

zip 안의 폴더·파일 이름은 CP949로 인코딩돼 있어서, macOS `unzip`으로는 깨집니다. Python `zipfile`로 풀면서 `cp437 → cp949`로 되돌려야 합니다.

**등고선 `N3L_F001.shp`**
- PolyLine, 8,570개
- 등고 간격 **5 m**, 높이 범위 5–770 m
- 속성: `CONT`/`HEIGHT`(등고수치), `DIVI`(CTD001 계곡선 / CTD002 주곡선 / CTD003 간곡선), `UFID`

**표고점 `N3P_F002.shp`**
- Point, 45,870개
- 속성: `NUME`/`HEIGHT`(수치), `UFID`

**좌표계 (둘 다 동일)**
```
EPSG:5174 — Korean 1985 / Modified Central Belt
Bessel 1841 / TM / CM 127.0028902777778 / lat_0 38.0
false_easting 200000, false_northing 500000, 단위 m
```
앱은 WGS84를 쓰므로 EPSG:5174 → EPSG:4326 변환이 반드시 필요합니다. 서울 범위는 X 179,278–216,168 / Y 436,260–466,558.

## 아직 없는 것

- **국토지리정보원 1m·5m DEM** — [국토정보플랫폼](https://map.ngii.go.kr/) 로그인 + 대용량 파일전송 S/W 필요. 등고선보다 훨씬 정밀하므로, 계정이 있으면 이걸로 대체하는 게 좋습니다.
- **서울시 도보 네트워크 공간정보** — [열린데이터광장 OA-21208](https://data.seoul.go.kr/dataList/OA-21208/S/1/datasetView.do)은 코드표 xlsx만 파일로 주고, 실제 노드·링크 형상은 Open API 인증키가 필요합니다. [공공데이터포털 파일본](https://www.data.go.kr/data/15125685/fileData.do)은 로그인이 필요합니다.

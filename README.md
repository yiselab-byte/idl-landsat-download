# IDL/ENVI + Python Landsat Processing Suite

USGS **Landsat Collection 2 Level-2**(지표면 반사율, SR) 영상을 다운로드하고,
ENVI/IDL로 시계열 지수 큐브(NDVI · BSI · SAVI · NBR)를 생성하는 루틴 모음.

[Sentinel-2용 `idl-s2-download`](https://github.com/yiselab-byte/idl-s2-download) 의 Landsat 대응판입니다.
Sentinel-2의 **MGRS TILE** 대신 Landsat은 **WRS-2 PATH/ROW** 체계를 사용합니다.

실제 사용은 **두 단계(두 명령)** 만으로 끝납니다.

```
① 다운로드   bash>  python landsat_download.py   USGS M2M API로 Scene(.tar) 다운로드
② 큐브 생성  ENVI>  landsat_cube_builder         Scene → 시계열 지수 큐브(.dat)
```

| 파일 | 역할 | 언어 |
|------|------|------|
| `landsat_download.py` | **① 다운로더**: USGS M2M API (path/row 또는 bbox) | Python |
| `landsat_cube_builder.pro` | **② 큐브 생성**: SR 스케일·세대별 밴드 매핑·QA 마스킹 | IDL/ENVI |

> 다운로더만 Python인 이유: USGS M2M API는 JSON 기반이라 Python(`requests`)이 훨씬 견고하고
> USGS 공식 예제도 Python으로 제공됩니다. 큐브 생성은 ENVI의 강점이라 IDL로 유지합니다.

---

## 0. 먼저 — 계정과 PATH/ROW 확인

### 계정 (EarthExplorer가 있으면 새 가입 불필요)

| 항목 | 할 일 |
|------|-------|
| ERS 계정 | 이미 있으면 그대로 사용 ([ers.cr.usgs.gov](https://ers.cr.usgs.gov)) |
| **M2M API access** | 프로필 → **Access Request** → "Machine-to-Machine API" 신청 (승인 수시간~2영업일) |
| **App Token** | [ers.cr.usgs.gov/password/appgenerate](https://ers.cr.usgs.gov/password/appgenerate) 에서 발급 (권장) |

> ⚠️ M2M access 승인 전에는 로그인 시 apiKey를 받지 못합니다. 먼저 Access Request부터 하세요.

### PATH/ROW (WRS-2)

- Landsat은 MGRS 타일이 아니라 **WRS-2 Path/Row** 격자를 씁니다 (예: `path=8, row=47`).
- AOI의 path/row는 [EarthExplorer](https://earthexplorer.usgs.gov) 지도에서 "WRS2" 격자를 켜서 확인하거나,
  USGS [WRS-2 변환 도구](https://landsat.usgs.gov/landsat_acq)로 위경도 → path/row 변환할 수 있습니다.
- path/row를 모르면 다운로더에서 `--bbox`로 위경도 범위 검색도 가능합니다.

---

## ① 다운로드 — `landsat_download.py`

```bash
pip install requests   # 최초 1회

# 토큰 방식 (권장) — path/row 지정
python landsat_download.py --username myid --token <APP_TOKEN> \
    --path 8 --row 47 --start 2015-01-01 --end 2025-12-31 \
    --out /data/yi/landsat/scenes --site-name DR_cotubanama \
    --satellites L8 L9 --cloud-max 40 --extract --verbose

# bbox 방식 (path/row 모를 때)
python landsat_download.py --username myid --token <APP_TOKEN> \
    --bbox -68.86 18.00 -68.49 18.40 --start 2015-01-01 --end 2025-12-31 \
    --out /data/yi/landsat/scenes --site-name DR_cotubanama --extract --verbose
```

위 예시는 Scene을 **`out/site_name`** = `/data/yi/landsat/scenes/DR_cotubanama`
폴더에 저장하고, `--extract` 지정 시 각 `.tar`를 `<SceneID>/` 폴더로 풀고 tar는 삭제합니다.
(이 폴더가 ② 큐브 생성의 `data_dir`로 그대로 들어갑니다.)

**옵션 요약**

| 옵션 | 설명 |
|------|------|
| `--username` | ERS 사용자명 (필수) |
| `--token` | ERS App Token (권장). 없으면 `--password` 또는 프롬프트 입력 |
| `--path`, `--row` | WRS-2 Path/Row (함께 지정). 예: `--path 8 --row 47` |
| `--bbox` | `LON_MIN LAT_MIN LON_MAX LAT_MAX` — path/row 대신 공간 검색 |
| `--start`, `--end` | `YYYY-MM-DD` (필수) |
| `--cloud-max` | 최대 운량 % (기본 40) |
| `--satellites` | `L4 L5 L7 L8 L9` 중 선택 (기본 `L8 L9`) |
| `--out` | 저장 루트 폴더 (필수) |
| `--site-name` | 하위 폴더 이름 (기본 `AOI`) |
| `--extract` | 다운로드 후 tar 자동 해제 + tar 삭제 |
| `--verbose` | 진행 상황 출력 |

**위성별 가용 기간 / 데이터셋**

| 위성 | 센서 | 기간 | M2M 데이터셋 |
|------|------|------|--------------|
| L9 | OLI-2/TIRS-2 | 2022 ~ 현재 | `landsat_ot_c2_l2` |
| L8 | OLI/TIRS | 2013-04 ~ 현재 | `landsat_ot_c2_l2` |
| L7 | ETM+ | 1999 ~ 현재 (2003+ SLC-off 줄무늬) | `landsat_etm_c2_l2` |
| L5 | TM | 1984 ~ 2013 | `landsat_tm_c2_l2` |
| L4 | TM | 1982 ~ 1993 | `landsat_tm_c2_l2` |

> 2000년대까지 내려가려면 `--satellites L5 L7 L8 L9` 처럼 지정하세요. 큐브 빌더가 세대별
> 밴드 차이를 자동 보정하므로 한 큐브에 섞여도 지수 값은 호환됩니다.

---

## ② 큐브 생성 — `landsat_cube_builder` (`landsat_cube_builder.pro`)

다운로드·해제한 Scene 폴더들에서 시계열 지수 큐브를 생성합니다.
**스트리밍 방식**: 씬 1장씩 처리·기록 → 수백 장도 메모리 일정 유지.

```idl
.compile landsat_cube_builder

ENVI> landsat_cube_builder, $
        data_dir='/data/yi/landsat/scenes/DR_cotubanama', $
        out_dir='/data/yi/landsat/cube_test', $
        site_name='DR_cotubanama', $
        lon_min=-68.8580, lon_max=-68.4855, $
        lat_min=18.0050,  lat_max=18.4010, $
        indices=['NBR','NDVI'], /headless
```

**키워드 요약**

| 키워드 | 설명 |
|--------|------|
| `DATA_DIR` | Scene 폴더(`L*_L2SP_*`)들이 있는 디렉토리 = ①의 `out/site_name` (필수) |
| `OUT_DIR` | 큐브 출력 폴더 (기본: `data_dir`) |
| `SITE_NAME` | **출력 파일 접두어**. 결과가 `DR_cotubanama_NBR.dat` 처럼 저장됨 |
| `LON_MIN/MAX`, `LAT_MIN/MAX` | **실제로 큐브를 잘라낼 WGS-84 위·경도 범위** (필수) |
| `PATHROW` | 특정 path/row만 처리 (예: `'008047'`). 생략 시 폴더 내 모든 Scene |
| `INDICES` | 처리할 지수 목록 (생략 시 4종 모두). 예: `['NBR','NDVI']` |
| `/HEADLESS` | ENVI GUI 없이 실행 |

**사용 가능한 지수 (`INDICES`)**

| 코드 | 지수 | 공식 (30 m, SR 반사율) | 범위 | 용도 |
|------|------|------------------------|------|------|
| `NDVI` | 정규식생지수 | (NIR − Red) / (NIR + Red) | −1 ~ 1 | 식생 활력 |
| `BSI`  | 나지지수 | (SWIR1+Red − NIR−Blue) / (SWIR1+Red + NIR+Blue) | −1 ~ 1 | 토양 노출 |
| `SAVI` | 토양보정식생지수 | 1.5 × (NIR − Red) / (NIR + Red + 0.5) | −1.5 ~ 1.5 | 식생(토양영향 보정) |
| `NBR`  | 정규탄화지수(산불) | (NIR − SWIR2) / (NIR + SWIR2) | −1 ~ 1 | 산불/탄화 탐지 |

> ⚠️ **NDRE는 지원하지 않습니다** — Landsat에는 적색경계(Red-Edge) 밴드가 없습니다.
> 요청하면 경고 후 자동 제외됩니다. (Red-Edge가 필요하면 Sentinel-2를 쓰세요.)

**위성 세대별 밴드 매핑** (큐브 빌더가 자동 분기)

| 의미 | L8/L9 (OLI) | L4/L5/L7 (TM/ETM+) |
|------|-------------|--------------------|
| Blue | B2 | B1 |
| Red | B4 | B3 |
| NIR | B5 | B4 |
| SWIR1 | B6 | B5 |
| SWIR2 | B7 | B7 |

**출력 파일** (ENVI Standard BSQ float32, NaN 마스킹)

```
<OUT_DIR>/
  <SITE_NAME>_<INDEX>.dat + .hdr   ← ENVI Time Series (wavelength = Julian Day)
  <SITE_NAME>_bands.csv            ← band_no, date_yyyymmdd, satellite, date_iso
```

**SR 변환 / 마스킹**

- 지표면 반사율 = `DN × 0.0000275 − 0.2`, Fill(DN=0) → NaN
- **QA_PIXEL 비트 마스킹**: Fill(0) · DilatedCloud(1) · Cirrus(2) · Cloud(3) · CloudShadow(4) → NaN

---

## 요구사항

| 항목 | 내용 |
|------|------|
| Python | 3.8+ (`pip install requests`). 3.12+ 권장(tar 안전 추출) |
| ENVI/IDL | ENVI 6.0+ / IDL 8.8+ (큐브 생성) |
| USGS 계정 | ERS + M2M API access 승인 |
| 데이터 | Landsat Collection 2 Level-2 (SR) |

---

## Git / GitHub

```bash
git add .
git commit -m "변경 내용 한 줄 설명"
git push

# 다른 PC에서 최신 받기
git pull
```

- App Token / 비밀번호는 코드에 직접 넣지 말 것 (`--token`으로 전달, `.gitignore`에 secret 제외)
- 다운로드된 위성 데이터(`.tar`, Scene 폴더, `.TIF`)와 생성 큐브(`.dat/.hdr`)는 `.gitignore`로 제외됨

#!/usr/bin/env python3
# =============================================================
#  landsat_download.py
#  USGS Landsat Collection 2 Level-2 (Surface Reflectance) 다운로더
#  ── USGS M2M (Machine-to-Machine) API 사용 ──
#
#  Sentinel-2용 uz_s2_download (IDL)의 Landsat 대응판.
#  TILE 대신 WRS-2 PATH/ROW (또는 bbox)로 검색하여
#  Scene 번들(.tar)을 받고, 선택적으로 압축을 해제합니다.
#
#  지원 위성/데이터셋 (USGS Collection 2 Level-2, 지표면 반사율)
#  ─────────────────────────────────────────────────────────
#    L8/L9 (OLI/TIRS) : landsat_ot_c2_l2   (2013-04 ~ 현재)
#    L7    (ETM+)      : landsat_etm_c2_l2  (1999 ~ 현재, SLC-off)
#    L4/L5 (TM)        : landsat_tm_c2_l2   (1984 ~ 2013)
#
#  인증
#  ─────────────────────────────────────────────────────────
#    - EarthExplorer(ERS) 계정 필요  (https://ers.cr.usgs.gov)
#    - 프로필 → Access Request 에서 "Machine-to-Machine API" 승인
#    - App Token 발급: https://ers.cr.usgs.gov/password/appgenerate
#    - 토큰 방식 권장(비밀번호를 코드/깃에 넣지 않음)
#
#  사용 예
#  ─────────────────────────────────────────────────────────
#    # 토큰 방식 (권장)
#    python landsat_download.py --username myid --token <APP_TOKEN> \
#        --path 8 --row 47 --start 2015-01-01 --end 2025-12-31 \
#        --out /data/yi/landsat/scenes --site-name DR_cotubanama \
#        --satellites L8 L9 --cloud-max 40 --extract
#
#    # bbox 방식 (path/row 모르면 위경도 범위로)
#    python landsat_download.py --username myid --token <APP_TOKEN> \
#        --bbox -68.86 18.00 -68.49 18.40 --start 2015-01-01 --end 2025-12-31 \
#        --out /data/yi/landsat/scenes --site-name DR_cotubanama --extract
#
#  의존성:  pip install requests
# =============================================================

import argparse
import getpass
import json
import os
import sys
import tarfile
import time
from datetime import datetime

import requests

M2M_BASE = "https://m2m.cr.usgs.gov/api/api/json/stable/"

# 위성 코드 → M2M 데이터셋 이름 (Collection 2 Level-2)
SATELLITE_DATASETS = {
    "L9": "landsat_ot_c2_l2",
    "L8": "landsat_ot_c2_l2",
    "L7": "landsat_etm_c2_l2",
    "L5": "landsat_tm_c2_l2",
    "L4": "landsat_tm_c2_l2",
}

# 한 데이터셋이 여러 위성을 포함하므로, 결과를 위성별로 다시 거르기 위한
# Display ID 접두어 매핑 (예: LC08=L8, LC09=L9, LE07=L7, LT05=L5, LT04=L4)
SATELLITE_PREFIX = {
    "L9": "LC09",
    "L8": "LC08",
    "L7": "LE07",
    "L5": "LT05",
    "L4": "LT04",
}


# -------------------------------------------------------------
#  M2M API 호출 헬퍼
# -------------------------------------------------------------
class M2MError(Exception):
    pass


def m2m_request(endpoint, payload, api_key=None, timeout=120):
    """M2M API에 POST 요청을 보내고 data 필드를 반환."""
    url = M2M_BASE + endpoint
    headers = {}
    if api_key:
        headers["X-Auth-Token"] = api_key

    resp = requests.post(url, json=payload, headers=headers, timeout=timeout)
    resp.raise_for_status()
    result = resp.json()

    if result.get("errorCode"):
        raise M2MError(f"{endpoint}: {result['errorCode']} - {result.get('errorMessage')}")

    return result.get("data")


def m2m_login(username, token=None, password=None):
    """login-token(권장) 또는 login으로 apiKey 획득."""
    if token:
        data = m2m_request("login-token", {"username": username, "token": token})
    elif password:
        data = m2m_request("login", {"username": username, "password": password})
    else:
        raise M2MError("token 또는 password 중 하나가 필요합니다.")
    if not data:
        raise M2MError("로그인 실패: apiKey를 받지 못했습니다. (M2M access 승인 여부 확인)")
    return data


def m2m_logout(api_key):
    try:
        m2m_request("logout", {}, api_key=api_key)
    except Exception:
        pass


# -------------------------------------------------------------
#  PATH/ROW 메타데이터 필터 ID 조회 (데이터셋마다 다름)
# -------------------------------------------------------------
def get_pathrow_filter_ids(dataset, api_key):
    """dataset-filters에서 'WRS Path' / 'WRS Row' 필터 ID를 찾는다."""
    filters = m2m_request("dataset-filters", {"datasetName": dataset}, api_key=api_key)
    path_id = row_id = None
    for f in filters or []:
        label = (f.get("fieldLabel") or "").lower()
        if "path" in label and path_id is None:
            path_id = f["id"]
        elif "row" in label and row_id is None:
            row_id = f["id"]
    if not path_id or not row_id:
        raise M2MError(f"{dataset}: WRS Path/Row 필터 ID를 찾지 못했습니다.")
    return path_id, row_id


def build_scene_filter(path, row, bbox, start, end, cloud_max,
                       path_id=None, row_id=None):
    """scene-search용 sceneFilter 구성."""
    scene_filter = {
        "acquisitionFilter": {"start": start, "end": end},
        "cloudCoverFilter": {"min": 0, "max": int(cloud_max), "includeUnknown": False},
    }

    if bbox is not None:
        lon_min, lat_min, lon_max, lat_max = bbox
        scene_filter["spatialFilter"] = {
            "filterType": "mbr",
            "lowerLeft": {"latitude": lat_min, "longitude": lon_min},
            "upperRight": {"latitude": lat_max, "longitude": lon_max},
        }

    if path is not None and row is not None and path_id and row_id:
        scene_filter["metadataFilter"] = {
            "filterType": "and",
            "childFilters": [
                {"filterType": "value", "filterId": path_id,
                 "value": str(int(path)), "operand": "="},
                {"filterType": "value", "filterId": row_id,
                 "value": str(int(row)), "operand": "="},
            ],
        }

    return scene_filter


# -------------------------------------------------------------
#  씬 검색 (페이지네이션)
# -------------------------------------------------------------
def search_scenes(dataset, scene_filter, api_key, verbose=False):
    """scene-search로 모든 결과를 수집해 [(entityId, displayId, date)] 반환."""
    results = []
    starting_number = 1
    max_results = 100

    while True:
        payload = {
            "datasetName": dataset,
            "sceneFilter": scene_filter,
            "maxResults": max_results,
            "startingNumber": starting_number,
            "metadataType": "summary",
        }
        data = m2m_request("scene-search", payload, api_key=api_key)
        if not data:
            break

        for s in data.get("results", []):
            results.append((
                s["entityId"],
                s.get("displayId", ""),
                s.get("temporalCoverage", {}).get("startDate", "")
                or s.get("publishDate", ""),
            ))

        total = data.get("totalHits", 0)
        starting_number += max_results
        if verbose:
            print(f"    검색 진행: {min(starting_number - 1, total)}/{total}")
        if starting_number > total:
            break

    return results


# -------------------------------------------------------------
#  다운로드 옵션 → 번들 productId 조회
# -------------------------------------------------------------
def get_bundle_downloads(dataset, entity_ids, api_key):
    """download-options에서 사용 가능한 'Product Bundle' (entityId, productId) 목록."""
    payload = {"datasetName": dataset, "entityIds": entity_ids}
    options = m2m_request("download-options", payload, api_key=api_key)

    downloads = []
    for opt in options or []:
        if not opt.get("available"):
            continue
        name = (opt.get("productName") or "").lower()
        # 전체 번들(.tar) 우선 — "Product Bundle"
        if "bundle" in name:
            downloads.append({
                "entityId": opt["entityId"],
                "productId": opt["id"],
                "displayId": opt.get("displayId", ""),
            })
    return downloads


# -------------------------------------------------------------
#  다운로드 요청 + URL 회수 (준비중인 항목은 polling)
# -------------------------------------------------------------
def request_download_urls(downloads, api_key, label, verbose=False):
    """download-request → (availableDownloads + preparingDownloads polling)."""
    payload = {
        "downloads": [
            {"entityId": d["entityId"], "productId": d["productId"]}
            for d in downloads
        ],
        "label": label,
    }
    data = m2m_request("download-request", payload, api_key=api_key)

    urls = {}  # entityId-ish (downloadId) → url
    for d in data.get("availableDownloads", []):
        urls[d.get("downloadId") or d["url"]] = d["url"]

    preparing = data.get("preparingDownloads", []) or []
    if preparing and verbose:
        print(f"    준비 중 {len(preparing)}건 — 서버 처리 대기")

    # 준비중 항목 polling (download-retrieve)
    if data.get("preparingDownloads"):
        for _ in range(60):  # 최대 약 10분 대기 (10초 * 60)
            time.sleep(10)
            ret = m2m_request("download-retrieve", {"label": label}, api_key=api_key)
            for d in ret.get("available", []):
                urls[d.get("downloadId") or d["url"]] = d["url"]
            if len(urls) >= len(downloads):
                break

    return list(urls.values())


# -------------------------------------------------------------
#  파일 스트리밍 다운로드 + tar 해제
# -------------------------------------------------------------
def download_file(url, out_dir, verbose=False):
    """URL을 스트리밍으로 out_dir에 저장. 파일명은 헤더/URL에서 추정."""
    with requests.get(url, stream=True, timeout=300) as r:
        r.raise_for_status()

        # 파일명 결정
        fname = None
        cd = r.headers.get("content-disposition", "")
        if "filename=" in cd:
            fname = cd.split("filename=")[-1].strip('"; ')
        if not fname:
            fname = url.split("/")[-1].split("?")[0]
        if not fname.endswith(".tar"):
            fname += ".tar"

        out_path = os.path.join(out_dir, fname)
        if os.path.exists(out_path):
            if verbose:
                print(f"    이미 존재 — 건너뜀: {fname}")
            return out_path

        tmp_path = out_path + ".part"
        total = int(r.headers.get("content-length", 0))
        done = 0
        with open(tmp_path, "wb") as f:
            for chunk in r.iter_content(chunk_size=1024 * 1024):
                if chunk:
                    f.write(chunk)
                    done += len(chunk)
                    if verbose and total:
                        pct = done * 100 // total
                        print(f"\r    다운로드 {fname}: {pct}%", end="", flush=True)
        if verbose:
            print()
        os.replace(tmp_path, out_path)
        return out_path


def extract_tar(tar_path, verbose=False):
    """tar → 같은 폴더의 <SceneID>/ 디렉토리로 해제. 이미 있으면 건너뜀."""
    base = os.path.basename(tar_path)[:-4]  # ".tar" 제거
    out_dir = os.path.join(os.path.dirname(tar_path), base)
    if os.path.isdir(out_dir) and os.listdir(out_dir):
        if verbose:
            print(f"    이미 해제됨 — 건너뜀: {base}")
        return out_dir

    os.makedirs(out_dir, exist_ok=True)
    with tarfile.open(tar_path) as tf:
        tf.extractall(out_dir, filter="data")  # path traversal 방지 (py3.12+)
    if verbose:
        print(f"    해제 완료: {base}/")
    return out_dir


# -------------------------------------------------------------
#  메인
# -------------------------------------------------------------
def main():
    ap = argparse.ArgumentParser(
        description="USGS Landsat C2 L2 다운로더 (M2M API, PATH/ROW 또는 bbox)")
    ap.add_argument("--username", required=True, help="EarthExplorer(ERS) 사용자명")
    ap.add_argument("--token", help="ERS App Token (권장)")
    ap.add_argument("--password", help="ERS 비밀번호 (토큰 없을 때만)")

    ap.add_argument("--path", type=int, help="WRS-2 Path (예: 8)")
    ap.add_argument("--row", type=int, help="WRS-2 Row (예: 47)")
    ap.add_argument("--bbox", type=float, nargs=4,
                    metavar=("LON_MIN", "LAT_MIN", "LON_MAX", "LAT_MAX"),
                    help="검색 bbox (path/row 대신)")

    ap.add_argument("--start", required=True, help="시작일 YYYY-MM-DD")
    ap.add_argument("--end", required=True, help="종료일 YYYY-MM-DD")
    ap.add_argument("--cloud-max", type=float, default=40.0, help="최대 운량 %% (기본 40)")
    ap.add_argument("--satellites", nargs="+", default=["L8", "L9"],
                    choices=list(SATELLITE_DATASETS.keys()),
                    help="대상 위성 (기본: L8 L9)")

    ap.add_argument("--out", required=True, help="저장 루트 폴더")
    ap.add_argument("--site-name", default="AOI", help="하위 폴더 이름 (기본 AOI)")
    ap.add_argument("--extract", action="store_true", help="다운로드 후 tar 자동 해제 + tar 삭제")
    ap.add_argument("--verbose", action="store_true", help="진행 상황 출력")
    args = ap.parse_args()

    if args.path is not None and args.row is None or \
       args.row is not None and args.path is None:
        ap.error("--path 와 --row 는 함께 지정해야 합니다.")
    if args.path is None and args.bbox is None:
        ap.error("--path/--row 또는 --bbox 중 하나는 필요합니다.")

    token = args.token
    password = args.password
    if not token and not password:
        password = getpass.getpass("ERS 비밀번호 (또는 --token 사용): ")

    out_root = os.path.join(args.out, args.site_name)
    os.makedirs(out_root, exist_ok=True)

    # 검색 시각 라벨 (download label 고유성 확보)
    label = "ls_dl_" + datetime.now().strftime("%Y%m%d%H%M%S")

    print("USGS M2M 로그인 중…")
    api_key = m2m_login(args.username, token=token, password=password)
    print("로그인 완료")

    # 위성 → 데이터셋 (중복 제거)
    datasets = {}
    for sat in args.satellites:
        datasets.setdefault(SATELLITE_DATASETS[sat], []).append(sat)

    total_ok = total_fail = 0
    try:
        for dataset, sats in datasets.items():
            print(f"\n=== 데이터셋: {dataset}  (위성 {', '.join(sats)}) ===")

            path_id = row_id = None
            if args.path is not None:
                path_id, row_id = get_pathrow_filter_ids(dataset, api_key)

            scene_filter = build_scene_filter(
                args.path, args.row, args.bbox, args.start, args.end,
                args.cloud_max, path_id, row_id)

            scenes = search_scenes(dataset, scene_filter, api_key, args.verbose)

            # 요청한 위성 접두어만 남김 (한 데이터셋에 L8+L9 등 혼재)
            wanted_prefixes = tuple(SATELLITE_PREFIX[s] for s in sats)
            scenes = [s for s in scenes
                      if s[1].startswith(wanted_prefixes) or not s[1]]
            print(f"검색 결과: {len(scenes)} 건")
            if not scenes:
                continue

            entity_ids = [s[0] for s in scenes]
            # download-options는 한 번에 너무 많으면 느려서 청크로 처리
            for i in range(0, len(entity_ids), 100):
                chunk = entity_ids[i:i + 100]
                downloads = get_bundle_downloads(dataset, chunk, api_key)
                if not downloads:
                    continue

                urls = request_download_urls(
                    downloads, api_key, label + f"_{i}", args.verbose)
                print(f"  다운로드 URL {len(urls)}건 확보")

                for j, url in enumerate(urls, 1):
                    try:
                        if args.verbose:
                            print(f"  [{j}/{len(urls)}] 다운로드 시작")
                        tar_path = download_file(url, out_root, args.verbose)
                        if args.extract:
                            extract_tar(tar_path, args.verbose)
                            os.remove(tar_path)
                            if args.verbose:
                                print("    tar 삭제 완료")
                        total_ok += 1
                    except Exception as e:
                        print(f"  [ERR] {e}", file=sys.stderr)
                        total_fail += 1
    finally:
        m2m_logout(api_key)

    print(f"\n완료: 성공 {total_ok}건, 실패 {total_fail}건")
    print(f"저장 위치: {out_root}")


if __name__ == "__main__":
    main()

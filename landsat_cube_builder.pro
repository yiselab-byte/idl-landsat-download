; ============================================================
;  landsat_cube_builder.pro
;  Landsat Collection 2 Level-2 (지표면 반사율) → ENVI 시계열 지수 큐브
;
;  Sentinel-2용 uz_s2_cube_builder (uz_s2_batch_run.pro)의 Landsat 대응판.
;  landsat_download.py 로 받은 Scene 폴더들을 입력으로 받아,
;  지정한 위경도 범위에 대해 시계열 지수 큐브(.dat)를 생성합니다.
;
;  포함 루틴
;  ─────────────────────────────────────────────────────────
;  ls_bbox_to_subrect(raster, lon_min, lat_min, lon_max, lat_max)
;    WGS-84 bbox → 픽셀 SUB_RECT [x1, y1, x2, y2]
;
;  ls_band_map(prefix)
;    위성 세대(prefix)에 맞는 SR 밴드 번호 매핑 반환
;
;  landsat_cube_builder  ← 메인 진입점
;    Scene 폴더들 → NDVI / BSI / SAVI / NBR 시계열 큐브
;    스트리밍 방식: 씬 1장씩 처리·기록 → 메모리 일정 유지
;
;  실행 방법 (ENVI IDL 콘솔)
;  ─────────────────────────────────────────────────────────
;    .compile landsat_cube_builder
;    landsat_cube_builder, $
;      data_dir='/data/yi/landsat/scenes/DR_cotubanama', $
;      out_dir='/data/yi/landsat/cube_test', $
;      site_name='DR_cotubanama', $
;      lon_min=-68.8580, lon_max=-68.4855, $
;      lat_min=18.0050,  lat_max=18.4010, $
;      indices=['NBR','NDVI'], /headless
;
;  Landsat C2 L2 핵심 사항
;  ─────────────────────────────────────────────────────────
;  · 지표면 반사율 = DN × 0.0000275 − 0.2  (SR 밴드 공통)
;  · Fill(DN=0) → NaN
;  · 모든 SR/QA 밴드 30 m, 동일 격자 (밴드 간 리샘플 불필요)
;  · QA_PIXEL 비트 마스킹: Fill·DilatedCloud·Cirrus·Cloud·CloudShadow 제거
;  · 위성 세대별 밴드 번호가 다름 (아래 ls_band_map 참조)
; ============================================================


; ============================================================
;  ls_bbox_to_subrect
;  WGS-84 bbox → 래스터 픽셀 SUB_RECT [x1, y1, x2, y2]
;  AOI 가 래스터 범위 밖이면 !null 반환
; ============================================================
function ls_bbox_to_subrect, raster, lon_min, lat_min, lon_max, lat_max
  compile_opt idl2

  sref = raster.spatialRef

  ; 네 꼭짓점 모두 변환 (투영 왜곡 대비)
  lons = [lon_min, lon_max, lon_min, lon_max]
  lats = [lat_min, lat_min, lat_max, lat_max]
  sref.ConvertLonLatToFile, lons, lats, xf, yf

  x1 = long(floor(min(xf))) > 0L
  y1 = long(floor(min(yf))) > 0L
  x2 = long(ceil(max(xf)))  < (raster.ncolumns - 1L)
  y2 = long(ceil(max(yf)))  < (raster.nrows    - 1L)

  if x2 le x1 || y2 le y1 then return, !null
  return, [x1, y1, x2, y2]
end


; ============================================================
;  ls_band_map
;  위성 세대 접두어 → SR 밴드 번호 매핑 (Blue/Red/NIR/SWIR1/SWIR2)
;
;    OLI  (LC08, LC09)        : Blue=B2, Red=B4, NIR=B5, SWIR1=B6, SWIR2=B7
;    TM/ETM+ (LT04,LT05,LE07) : Blue=B1, Red=B3, NIR=B4, SWIR1=B5, SWIR2=B7
;
;  반환: hash('blue','red','nir','swir1','swir2') → 'B#' 문자열
;        알 수 없는 접두어이면 !null
; ============================================================
function ls_band_map, prefix
  compile_opt idl2

  pu = strupcase(prefix)
  if pu eq 'LC08' || pu eq 'LC09' then begin
    return, hash('blue','B2', 'red','B4', 'nir','B5', $
                 'swir1','B6', 'swir2','B7')
  endif else if pu eq 'LT04' || pu eq 'LT05' || pu eq 'LE07' then begin
    return, hash('blue','B1', 'red','B3', 'nir','B4', $
                 'swir1','B5', 'swir2','B7')
  endif

  return, !null
end


; ============================================================
;  landsat_cube_builder  — 범용 스트리밍 버전
;
;  Landsat C2 L2 Scene 폴더 → ENVI 시계열 지수 큐브
;
;  핵심 설계: 스트리밍 방식 (메모리에 전체 스택 보유하지 않음)
;  ─────────────────────────────────────────────────────────
;    Pass 1 (scan) : 유효 씬 목록 + 기준 크기(ref_ns×ref_nl) 확인
;    Pass 2 (write): ENVI 파일을 먼저 NaN으로 초기화 →
;                    씬마다 한 밴드씩 디스크에 직접 기록 →
;                    메모리 사용 = 1개 씬 분량만 유지
;
;  출력 지수 (30 m, SR 반사율 기반)
;  ─────────────────────────────────────────────────────────
;    NDVI = (NIR - Red) / (NIR + Red)
;    BSI  = (SWIR1 + Red - NIR - Blue) / (SWIR1 + Red + NIR + Blue)
;    SAVI = 1.5*(NIR - Red)/(NIR + Red + 0.5)  [L=0.5]
;    NBR  = (NIR - SWIR2) / (NIR + SWIR2)   [산불지수]
;
;  ※ NDRE는 Landsat에 적색경계(RedEdge) 밴드가 없어 지원하지 않습니다.
;
;  키워드
;  ─────────────────────────────────────────────────────────
;  DATA_DIR  Scene 폴더(L*_L2SP_*)들이 있는 디렉토리 (필수)
;            = landsat_download.py 의 out/site_name
;  OUT_DIR   출력 폴더 (필수)
;  SITE_NAME 출력 파일 접두어 (예: 'DR_cotubanama')  기본: 'AOI'
;  LON_MIN, LON_MAX, LAT_MIN, LAT_MAX  WGS-84 AOI bbox (필수)
;  PATHROW   특정 path/row만 처리 (예: '008047') 없으면 모든 씬
;  INDICES   처리할 지수 목록, 예: ['NDVI','NBR']  기본: 4종 모두
;  /HEADLESS  ENVI GUI 없이 실행
; ============================================================
pro landsat_cube_builder, $
    data_dir  = data_dir,  $
    out_dir   = out_dir,   $
    site_name = site_name, $
    lon_min   = lon_min,   $
    lon_max   = lon_max,   $
    lat_min   = lat_min,   $
    lat_max   = lat_max,   $
    pathrow   = pathrow,   $
    indices   = indices,   $
    headless  = headless

  compile_opt idl2

  ; ── 기본값 / 입력 검증 ───────────────────────────────────
  if n_elements(data_dir)  eq 0 then begin
    print, 'landsat_cube_builder: DATA_DIR(Scene 폴더 위치)를 지정해야 합니다.'
    return
  endif
  if n_elements(out_dir)   eq 0 then out_dir   = data_dir
  if n_elements(site_name) eq 0 then site_name = 'AOI'

  if n_elements(lon_min) eq 0 || n_elements(lon_max) eq 0 || $
     n_elements(lat_min) eq 0 || n_elements(lat_max) eq 0 then begin
    print, 'landsat_cube_builder: AOI bbox를 지정해야 합니다.'
    print, '  예) landsat_cube_builder, data_dir=''...'', $'
    print, '        lon_min=-68.86, lon_max=-68.49, lat_min=18.00, lat_max=18.40'
    return
  endif

  ; 처리할 지수 목록 (NDRE 미지원)
  ALL_INDICES = ['NDVI', 'BSI', 'SAVI', 'NBR']
  if n_elements(indices) eq 0 then $
    idx_list = ALL_INDICES $
  else $
    idx_list = strupcase(indices)

  ; NDRE 요청 시 경고 후 제외
  keep = where(idx_list ne 'NDRE', n_keep)
  if n_keep lt n_elements(idx_list) then begin
    print, '  [경고] NDRE는 Landsat에서 지원되지 않습니다 (적색경계 밴드 없음). 제외합니다.'
    if n_keep eq 0 then return
    idx_list = idx_list[keep]
  endif

  ; 선택된 지수가 필요로 하는 밴드 결정
  has = hash()
  foreach k, ['ndvi','bsi','savi','nbr'] do has[k] = 0B
  foreach idx_nm, idx_list do begin
    case strupcase(idx_nm) of
      'NDVI': has['ndvi'] = 1B
      'BSI' : has['bsi']  = 1B
      'SAVI': has['savi'] = 1B
      'NBR' : has['nbr']  = 1B
      else  :
    endcase
  endforeach
  need_red   = has['ndvi'] || has['bsi'] || has['savi']
  need_nir   = has['ndvi'] || has['bsi'] || has['savi'] || has['nbr']
  need_blue  = has['bsi']
  need_swir1 = has['bsi']
  need_swir2 = has['nbr']

  NODATA      = !values.f_nan
  SR_SCALE    = 0.0000275d
  SR_OFFSET   = -0.2d
  MIN_DENOM_2 = 0.02
  MIN_DENOM_4 = 0.04
  SAVI_L      = 0.5

  ; QA_PIXEL 거부 비트 마스크 (C2):
  ;   bit0 Fill, bit1 DilatedCloud, bit2 Cirrus, bit3 Cloud, bit4 CloudShadow
  QA_BITS   = [0, 1, 2, 3, 4]   ; 거부할 비트 위치
  qa_mask_val = 0US
  for qb = 0, n_elements(QA_BITS) - 1 do $
    qa_mask_val = qa_mask_val OR ishft(1US, QA_BITS[qb])

  ; ── ENVI 시작 ────────────────────────────────────────────
  e = envi(/current)
  if ~obj_valid(e) then begin
    if keyword_set(headless) then e = envi(/headless) else e = envi()
  endif

  if ~file_test(out_dir, /directory) then file_mkdir, out_dir

  ; ── Scene 폴더 수집 ──────────────────────────────────────
  ; landsat_download.py 는 <SceneDisplayID>/ 폴더로 해제함
  scene_pattern = data_dir + path_sep() + 'L*_L2SP_*'
  scenes = file_search(scene_pattern, /test_directory, count=n_scene)
  if n_scene eq 0 then begin
    print, 'Scene 폴더를 찾을 수 없습니다: ' + scene_pattern
    return
  endif

  ; path/row 필터 + 날짜 파싱
  ; Display ID: LC08_L2SP_PPPRRR_YYYYMMDD_proc_02_T1
  scene_dates = strarr(n_scene)
  for _i = 0L, n_scene - 1 do begin
    _p = strsplit(file_basename(scenes[_i]), '_', /extract)
    if n_elements(_p) ge 4 && strlen(_p[3]) ge 8 then $
      scene_dates[_i] = strmid(_p[3], 0, 8) $
    else $
      scene_dates[_i] = '99999999'
  endfor

  if n_elements(pathrow) gt 0 then begin
    pr = strtrim(pathrow, 2)
    keep = list()
    for _i = 0L, n_scene - 1 do begin
      _p = strsplit(file_basename(scenes[_i]), '_', /extract)
      if n_elements(_p) ge 3 && _p[2] eq pr then keep.add, _i
    endfor
    if keep.count() eq 0 then begin
      print, 'path/row=' + pr + ' 에 해당하는 Scene이 없습니다.'
      return
    endif
    kidx = keep.toArray()
    scenes = scenes[kidx]  &  scene_dates = scene_dates[kidx]
    n_scene = n_elements(scenes)
  endif

  ; 날짜순 정렬
  sort_idx = sort(scene_dates)
  scenes      = scenes[sort_idx]
  scene_dates = scene_dates[sort_idx]
  print, string(n_scene, format='(%"Scene %d개 발견 (날짜순)")')

  ; ────────────────────────────────────────────────────────
  ; Pass 1: 유효 씬 목록 구축 + 기준 픽셀 크기 결정
  ; ────────────────────────────────────────────────────────
  print, '── Pass 1: 유효 씬 스캔 중...'
  valid_scenes = strarr(n_scene)
  valid_dates  = strarr(n_scene)
  valid_sats   = strarr(n_scene)
  valid_rects  = lonarr(4, n_scene)
  n_valid = 0L
  ref_ns = 0L  &  ref_nl = 0L  &  ref_sref = !null

  for i = 0L, n_scene - 1 do begin
    scene = scenes[i]
    name  = file_basename(scene)
    parts = strsplit(name, '_', /extract)
    if n_elements(parts) lt 4 then continue
    prefix   = parts[0]
    date_str = strmid(parts[3], 0, 8)

    bmap = ls_band_map(prefix)
    if ~isa(bmap, 'HASH') then continue   ; 알 수 없는 위성 세대

    ; Red(또는 NIR) 밴드로 기준 격자 확인
    ref_band = need_red ? bmap['red'] : bmap['nir']
    bfile = (file_search(scene + path_sep() + '*_SR_' + ref_band + '.TIF'))[0]
    if bfile eq '' then continue

    catch, err
    if err ne 0 then begin
      catch, /cancel
      continue
    endif
    r_ref    = e.openRaster(bfile)
    sub_rect = ls_bbox_to_subrect(r_ref, lon_min, lat_min, lon_max, lat_max)
    if n_elements(sub_rect) eq 0 then begin
      r_ref.close
      catch, /cancel
      continue
    endif
    x1 = sub_rect[0]  &  y1 = sub_rect[1]
    x2 = sub_rect[2]  &  y2 = sub_rect[3]
    ns = x2 - x1 + 1  &  nl = y2 - y1 + 1

    if ref_ns eq 0 then begin
      ref_ns = ns  &  ref_nl = nl
      sub_r  = ENVISubsetRaster(r_ref, SUB_RECT=sub_rect)
      ref_sref = sub_r.spatialRef
    endif else begin
      if ns lt long(ref_ns * 0.75) || nl lt long(ref_nl * 0.75) then begin
        r_ref.close
        catch, /cancel
        continue
      endif
    endelse
    r_ref.close
    catch, /cancel

    valid_scenes[n_valid] = scene
    valid_dates[n_valid]  = date_str
    valid_sats[n_valid]   = strupcase(prefix)
    valid_rects[*, n_valid] = sub_rect
    n_valid++
  endfor

  if n_valid eq 0 then begin
    print, site_name + ': 유효한 씬이 없습니다 — bbox 또는 data_dir을 확인하세요.'
    return
  endif
  valid_scenes = valid_scenes[0:n_valid-1]
  valid_dates  = valid_dates[0:n_valid-1]
  valid_sats   = valid_sats[0:n_valid-1]
  valid_rects  = valid_rects[*, 0:n_valid-1]
  print, string(n_valid, ref_ns, ref_nl, $
                format='(%"  유효 씬 %d개, 기준 크기 %d×%d픽셀")')

  ; ── 밴드 메타데이터 구축 ─────────────────────────────────
  n_bands     = n_valid
  band_names  = strarr(n_bands)
  julian_days = dblarr(n_bands)
  for ib = 0, n_bands - 1 do begin
    yy = long(strmid(valid_dates[ib], 0, 4))
    mm = long(strmid(valid_dates[ib], 4, 2))
    dd = long(strmid(valid_dates[ib], 6, 2))
    band_names[ib]  = string(yy, mm, dd, format='(%"%04d-%02d-%02d")')
    julian_days[ib] = julday(mm, dd, yy, 12, 0, 0)
  endfor

  ; ────────────────────────────────────────────────────────
  ; Pass 2: 출력 파일 초기화 (S2 빌더와 동일한 스트리밍 I/O)
  ; ────────────────────────────────────────────────────────
  print, '── Pass 2: 출력 파일 초기화...'
  bytes_per_band = long64(ref_ns) * long64(ref_nl) * 4L

  nan1 = replicate(NODATA, ref_ns, ref_nl, 1)
  out_paths = hash()
  foreach idx_nm, idx_list do begin
    op = out_dir + path_sep() + site_name + '_' + idx_nm + '.dat'
    out_paths[idx_nm] = op
    dummy_r = ENVIRaster(nan1, uri=op, spatialRef=ref_sref, interleave='bsq')
    dummy_r.metadata['data ignore value'] = NODATA
    dummy_r.save  &  dummy_r.close
  endforeach
  nan1 = !null

  ; HDR 업데이트: bands → n_bands, 밴드명/wavelength/time
  jd_strs = strtrim(string(julian_days, format='(F15.4)'), 2)
  foreach idx_nm, idx_list do begin
    op       = out_paths[idx_nm]
    hdr_path = file_dirname(op) + path_sep() + $
               file_basename(op, '.dat') + '.hdr'
    n_hl = file_lines(hdr_path)
    hls  = strarr(n_hl)
    openr, rl, hdr_path, /get_lun  &  readf, rl, hls  &  free_lun, rl
    drop = ['bands ', 'band names', 'wavelength', 'time ', 'data ignore value']
    openw, wl, hdr_path, /get_lun
    for il = 0, n_hl - 1 do begin
      lo = strlowcase(strtrim(hls[il], 2))
      ok = 1B
      foreach dk, drop do if strpos(lo, dk) eq 0 then ok = 0B
      if ok then printf, wl, hls[il]
    endfor
    printf, wl, 'bands = ' + strtrim(n_bands, 2)
    printf, wl, 'data ignore value = NaN'
    printf, wl, 'band names = {' + strjoin(band_names, ', ') + '}'
    printf, wl, 'wavelength units = Time'
    printf, wl, 'wavelength = {' + strjoin(jd_strs, ', ') + '}'
    printf, wl, 'time = {' + strjoin(band_names, ', ') + '}'
    free_lun, wl
  endforeach

  ; 이진 파일 전체 NaN 초기화 + LUN 보유
  nan_band = replicate(NODATA, ref_ns * ref_nl)
  out_luns = hash()
  foreach idx_nm, idx_list do begin
    op = out_paths[idx_nm]
    openw, lun, op, /get_lun
    for ib = 0L, n_bands - 1 do writeu, lun, nan_band
    out_luns[idx_nm] = lun
    print, '  초기화: ' + op
  endforeach
  nan_band = !null

  ; CSV
  csv_path = out_dir + path_sep() + site_name + '_bands.csv'
  openw, lun_csv, csv_path, /get_lun
  printf, lun_csv, 'band_no,date_yyyymmdd,satellite,date_iso'

  ; ────────────────────────────────────────────────────────
  ; Pass 2 씬 루프
  ; ────────────────────────────────────────────────────────
  print, '── Pass 2: 씬별 처리 + 기록 중...'
  for ib = 0L, n_bands - 1 do begin

    scene    = valid_scenes[ib]
    date_str = valid_dates[ib]
    sat_str  = valid_sats[ib]
    sub_rect = valid_rects[*, ib]

    x1 = sub_rect[0]  &  y1 = sub_rect[1]
    x2 = sub_rect[2]  &  y2 = sub_rect[3]
    ns = x2 - x1 + 1  &  nl = y2 - y1 + 1

    bmap = ls_band_map(sat_str)

    catch, err
    if err ne 0 then begin
      catch, /cancel
      print, string(ib+1, n_bands, file_basename(scene), $
             format='(%"  [%d/%d] 처리실패(NaN유지): %s")')
      print, '   → ' + !error_state.msg
      printf, lun_csv, string(ib+1, date_str, sat_str, band_names[ib], $
                              format='(%"%d,%s,%s,%s (ERROR)")')
      continue
    endif

    ; ── SR 밴드 읽기 (필요한 것만) ────────────────────────
    ; 헬퍼: DN → 반사율, Fill(0) → NaN
    red = !null  &  nir = !null  &  blue = !null
    swir1 = !null  &  swir2 = !null

    if need_red then begin
      f = (file_search(scene + path_sep() + '*_SR_' + bmap['red'] + '.TIF'))[0]
      r = e.openRaster(f)
      dn = double(reform(r.getData(sub_rect=sub_rect, interleave='bsq')))
      r.close
      red = float(dn * SR_SCALE + SR_OFFSET)
      red[where(dn eq 0, /null)] = NODATA
    endif
    if need_nir then begin
      f = (file_search(scene + path_sep() + '*_SR_' + bmap['nir'] + '.TIF'))[0]
      r = e.openRaster(f)
      dn = double(reform(r.getData(sub_rect=sub_rect, interleave='bsq')))
      r.close
      nir = float(dn * SR_SCALE + SR_OFFSET)
      nir[where(dn eq 0, /null)] = NODATA
    endif
    if need_blue then begin
      f = (file_search(scene + path_sep() + '*_SR_' + bmap['blue'] + '.TIF'))[0]
      r = e.openRaster(f)
      dn = double(reform(r.getData(sub_rect=sub_rect, interleave='bsq')))
      r.close
      blue = float(dn * SR_SCALE + SR_OFFSET)
      blue[where(dn eq 0, /null)] = NODATA
    endif
    if need_swir1 then begin
      f = (file_search(scene + path_sep() + '*_SR_' + bmap['swir1'] + '.TIF'))[0]
      r = e.openRaster(f)
      dn = double(reform(r.getData(sub_rect=sub_rect, interleave='bsq')))
      r.close
      swir1 = float(dn * SR_SCALE + SR_OFFSET)
      swir1[where(dn eq 0, /null)] = NODATA
    endif
    if need_swir2 then begin
      f = (file_search(scene + path_sep() + '*_SR_' + bmap['swir2'] + '.TIF'))[0]
      r = e.openRaster(f)
      dn = double(reform(r.getData(sub_rect=sub_rect, interleave='bsq')))
      r.close
      swir2 = float(dn * SR_SCALE + SR_OFFSET)
      swir2[where(dn eq 0, /null)] = NODATA
    endif

    ; ── QA_PIXEL 마스크 ───────────────────────────────────
    fqa = (file_search(scene + path_sep() + '*_QA_PIXEL.TIF'))[0]
    if fqa ne '' then begin
      rqa = e.openRaster(fqa)
      qa  = uint(reform(rqa.getData(sub_rect=sub_rect, interleave='bsq')))
      rqa.close
      mask = (qa AND qa_mask_val) eq 0US   ; 거부비트가 하나도 없으면 유효
      qa = !null
    endif else begin
      mask = replicate(1B, ns, nl)
    endelse
    valid_idx = where(mask gt 0B, n_good)
    mask = !null

    ; ── 지수 계산 + 기록 ─────────────────────────────────
    foreach idx_nm, idx_list do begin
      band_data = replicate(NODATA, ref_ns, ref_nl)

      if n_good gt 0 then begin
        case strupcase(idx_nm) of
          'NDVI': begin
            denom = nir[valid_idx] + red[valid_idx]
            good  = where(denom gt MIN_DENOM_2, cnt)
            if cnt gt 0 then begin
              val = (nir[valid_idx[good]] - red[valid_idx[good]]) / denom[good]
              bad = where(val lt -1.0 or val gt 1.0, nb)
              if nb gt 0 then val[bad] = NODATA
              band_data[valid_idx[good]] = val
            endif
          end
          'BSI': begin
            denom = swir1[valid_idx] + red[valid_idx] + nir[valid_idx] + blue[valid_idx]
            good  = where(denom gt MIN_DENOM_4, cnt)
            if cnt gt 0 then begin
              val = (swir1[valid_idx[good]] + red[valid_idx[good]] $
                    - nir[valid_idx[good]] - blue[valid_idx[good]]) / denom[good]
              bad = where(val lt -1.0 or val gt 1.0, nb)
              if nb gt 0 then val[bad] = NODATA
              band_data[valid_idx[good]] = val
            endif
          end
          'SAVI': begin
            denom = nir[valid_idx] + red[valid_idx] + SAVI_L
            good  = where(denom gt (MIN_DENOM_2 + SAVI_L), cnt)
            if cnt gt 0 then begin
              val = 1.5 * (nir[valid_idx[good]] - red[valid_idx[good]]) / denom[good]
              bad = where(val lt -1.5 or val gt 1.5, nb)
              if nb gt 0 then val[bad] = NODATA
              band_data[valid_idx[good]] = val
            endif
          end
          'NBR': begin
            denom = nir[valid_idx] + swir2[valid_idx]
            good  = where(denom gt MIN_DENOM_2, cnt)
            if cnt gt 0 then begin
              val = (nir[valid_idx[good]] - swir2[valid_idx[good]]) / denom[good]
              bad = where(val lt -1.0 or val gt 1.0, nb)
              if nb gt 0 then val[bad] = NODATA
              band_data[valid_idx[good]] = val
            endif
          end
          else: ; 알 수 없는 지수명 → NaN 유지
        endcase
      endif

      ; ref 크기보다 작으면 앞부분만 채움 (나머지 NaN)
      if ns lt ref_ns || nl lt ref_nl then begin
        tmp = replicate(NODATA, ref_ns, ref_nl)
        tmp[0:ns-1, 0:nl-1] = band_data[0:ns-1, 0:nl-1]
        band_data = tmp
      endif

      lun_w = out_luns[idx_nm]
      point_lun, lun_w, long64(ib) * bytes_per_band
      writeu, lun_w, float(band_data)
      band_data = !null
    endforeach

    red = !null  &  nir = !null  &  blue = !null
    swir1 = !null  &  swir2 = !null  &  valid_idx = !null
    catch, /cancel

    printf, lun_csv, string(ib+1, date_str, sat_str, band_names[ib], $
                            format='(%"%d,%s,%s,%s")')
    print, string(ib+1, n_bands, sat_str, date_str, n_good, ns*nl, $
                  format='(%"  [%d/%d] %s %s  유효픽셀 %d/%d")')

  endfor  ; 씬 루프

  free_lun, lun_csv
  print, string(csv_path, n_bands, format='(%"  → CSV: %s  (%d행)")')

  foreach idx_nm, idx_list do begin
    free_lun, out_luns[idx_nm]
    print, '  → ' + out_paths[idx_nm]
  endforeach

  ; GUI 모드 + NDVI 처리 시 뷰어 로드
  if ~keyword_set(headless) && $
     (where(strupcase(idx_list) eq 'NDVI'))[0] ge 0 then begin
    view   = e.GetView()
    ndvi_r = e.openRaster(out_paths['NDVI'])
    view.createLayer, ndvi_r
    print, '  ENVI 뷰어 로드: ' + site_name + '_NDVI.dat'
  endif

  print, ''
  print, '=== ' + site_name + ' 완료 ==='
  print, '출력 폴더: ' + out_dir
end

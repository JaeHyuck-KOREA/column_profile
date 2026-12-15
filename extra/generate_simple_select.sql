/* =====================================================================
   [3] 단순 SELECT 버전 - 테이블별 조회 SQL 만들기
   대상: Azure SQL Database / Managed Instance, SQL Server 2019 이상

   변수, 반복문, 동적 SQL 없이 SELECT 한 문장으로만 동작합니다.

   대상 지정 (아래 cfg의 두 줄)
       테이블 하나     schema_filter = N'dbo'   table_filter = N'TB_CUSTOMER'
       스키마 전체     schema_filter = N'dbo'   table_filter = N'%'
       DB 전체         schema_filter = N'%'     table_filter = N'%'
       테이블 목록     schema_filter = N'dbo'   table_list   = N'TB_A, TB_B, TB_C'
     % 가 없으면 정확히 같은 이름만, % 가 있으면 패턴(LIKE)으로 찾습니다.
     table_list 를 넣으면 table_filter 는 무시합니다. 쉼표·세미콜론·공백·줄바꿈 어느 것으로 구분해도 되고,
     다른 스키마 테이블은 N'sales.TB_X' 처럼 스키마를 붙이면 됩니다.

   뽑는 항목
     테이블명, 컬럼명, 컬럼순서, 전체 행수, NULL 비율(공백 포함),
     최소값, 최대값, 최소길이, 최대길이, 유니크값 개수, 샘플값(최대 10건)

   사용법
     1) 아래 cfg의 스키마·테이블을 바꾸고 이 쿼리를 실행합니다.
        이 쿼리는 시스템 카탈로그(sys.*)만 읽고 실제 테이블은 읽지 않습니다.
     2) 결과의 [실행할_SQL] 칸을 클릭하면 새 창에 SQL이 열립니다.
     3) 새 창 첫 줄의 "<?sql" 를 지우고 F5로 실행합니다.
        (마지막 줄 "--?>" 는 주석이라 그대로 둬도 됩니다.)

   정확 / 샘플링 (cfg의 use_sampling)
       0 -> 모든 테이블을 전체 읽어 정확한 값
       1 -> sample_over_rows 건 이상인 테이블만 샘플링(근사), 미만은 정확
     정확: 전체 스캔, 유니크 정확, 긴 텍스트 전체 길이, 커밋된 데이터만
     샘플: TABLESAMPLE로 약 sample_rows행만, 유니크 근사(오차 약 2%), 긴 텍스트 앞 4000자, WITH (NOLOCK)

   만들어지는 SQL도 SELECT 한 문장이며 다음과 같이 부하를 줄입니다.
     - 통계는 테이블 1회 스캔으로 모든 컬럼을 한꺼번에 집계
     - MAXDOP 1, 메모리 부여 상한 5%
     - 샘플값은 앞쪽 일부 행에서만 뽑음
     - 비영속 계산 컬럼은 제외
   ===================================================================== */
WITH cfg AS (
    SELECT N'dbo'                  AS schema_filter,     -- 스키마명, 전체는 N'%'
           N'TB_CUSTOMER'          AS table_filter,      -- 테이블명, 스키마 전체는 N'%'  (% 가 있으면 LIKE 패턴)
           CAST(NULL AS NVARCHAR(MAX)) AS table_list,    -- 테이블 목록 (예: N'TB_A, TB_B, sales.TB_C'), NULL 이면 table_filter 사용
           1                       AS use_sampling,      -- 0 = 모든 테이블 정확 / 1 = 아래 기준 이상만 샘플링
           CAST(1000000 AS BIGINT) AS sample_over_rows,  -- 샘플링 기준 행수 (이 건수 이상이면 샘플링)
           1000000                 AS sample_rows,       -- 샘플링할 때 읽을 대략적 행수
           1000                    AS sample_scan_rows,  -- 샘플값을 뽑을 때 읽는 앞쪽 행수
           100                     AS max_len            -- 최소/최대/샘플값 표시 최대 글자수
),
tabs AS (   -- 대상 테이블 (메타데이터)
    SELECT t.object_id,
           s.name AS schema_name,
           t.name AS table_name,
           QUOTENAME(s.name) + N'.' + QUOTENAME(t.name) AS obj,
           r.row_count,
           CASE WHEN cfg.use_sampling = 1 AND r.row_count >= cfg.sample_over_rows THEN 1 ELSE 0 END AS sampled
    FROM sys.tables  AS t
    JOIN sys.schemas AS s ON s.schema_id = t.schema_id
    CROSS JOIN cfg
    CROSS APPLY (SELECT SUM(p.rows) AS row_count FROM sys.partitions AS p
                  WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS r
    -- 테이블 목록 정리: 쉼표·세미콜론·공백·탭·줄바꿈을 모두 구분자로, 대괄호는 제거
    CROSS APPLY (SELECT CASE WHEN NULLIF(LTRIM(RTRIM(ISNULL(cfg.table_list, N''))), N'') IS NULL THEN NULL
                     ELSE N',' + REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(cfg.table_list,
                              N' ', N','), NCHAR(9), N','), NCHAR(10), N','), NCHAR(13), N','), N';', N','), N'[', N''), N']', N'') + N','
                     END AS lst) AS L
    WHERE t.is_ms_shipped = 0
      AND t.is_external   = 0
      AND (   (L.lst IS NULL AND (s.name = cfg.schema_filter OR (CHARINDEX(N'%', cfg.schema_filter) > 0 AND s.name LIKE cfg.schema_filter))
                             AND (t.name = cfg.table_filter  OR (CHARINDEX(N'%', cfg.table_filter)  > 0 AND t.name LIKE cfg.table_filter)))
           OR (L.lst IS NOT NULL
               AND (CHARINDEX(N',' + s.name + N'.' + t.name + N',', L.lst) > 0
                    OR ((s.name = cfg.schema_filter OR (CHARINDEX(N'%', cfg.schema_filter) > 0 AND s.name LIKE cfg.schema_filter))
                        AND CHARINDEX(N',' + t.name + N',', L.lst) > 0))))
),
cols AS (   -- 컬럼 분류: S 문자 / D 날짜 / N 숫자·bit·GUID / X 통계 제외 타입 / C 비영속 계산 컬럼
    SELECT c.object_id,
           ROW_NUMBER() OVER (PARTITION BY c.object_id ORDER BY c.column_id) AS i,
           c.name  AS col,
           ty.name AS typ,
           k.cat,
           x.expr,
           b.base,
           tb.sampled,
           CASE WHEN k.cat = 'S' AND (c.max_length = -1 OR b.base IN ('text', 'ntext')) AND tb.sampled = 1
                THEN 1 ELSE 0 END AS is_lob,
           -- 길이: 문자형은 글자 수, 정수·소수형은 문자로 바꾼 자릿수, 그 밖의 타입은 NULL
           CASE WHEN k.cat = 'S' THEN N'LEN(a.c{i})'
                WHEN b.base IN ('tinyint', 'smallint', 'int', 'bigint', 'decimal', 'numeric')
                     THEN N'LEN(CONVERT(NVARCHAR(50), a.c{i}))'
                END AS lexpr
    FROM tabs AS tb
    CROSS JOIN cfg
    JOIN sys.columns AS c  ON c.object_id = tb.object_id
    JOIN sys.types   AS ty ON ty.user_type_id = c.user_type_id
    LEFT JOIN sys.computed_columns AS cc
           ON cc.object_id = c.object_id AND cc.column_id = c.column_id
    CROSS APPLY (SELECT CASE WHEN ty.is_assembly_type = 1 THEN ty.name
                             ELSE TYPE_NAME(c.system_type_id) END AS base) AS b
    CROSS APPLY (SELECT CASE
            WHEN cc.is_persisted = 0 THEN 'C'
            WHEN c.is_column_set = 1 THEN 'X'
            WHEN b.base IN ('char', 'varchar', 'nchar', 'nvarchar', 'text', 'ntext') THEN 'S'
            WHEN b.base IN ('date', 'datetime', 'datetime2', 'smalldatetime', 'datetimeoffset', 'time') THEN 'D'
            WHEN b.base IN ('tinyint', 'smallint', 'int', 'bigint', 'decimal', 'numeric', 'float', 'real',
                            'money', 'smallmoney', 'bit', 'uniqueidentifier') THEN 'N'
            ELSE 'X' END AS cat) AS k
    CROSS APPLY (SELECT CASE
            WHEN k.cat = 'S' AND (c.max_length = -1 OR b.base IN ('text', 'ntext')) AND tb.sampled = 0
                 THEN N'CAST(' + QUOTENAME(c.name) + N' AS NVARCHAR(MAX))'
            WHEN k.cat = 'S' AND (c.max_length = -1 OR b.base IN ('text', 'ntext'))
                 THEN N'CAST(SUBSTRING(' + QUOTENAME(c.name) + N', 1, 4000) AS NVARCHAR(4000))'
            WHEN b.base = 'bit'
                 THEN N'CAST(' + QUOTENAME(c.name) + N' AS TINYINT)'
            ELSE QUOTENAME(c.name) END AS expr) AS x
),
frag AS (   -- 컬럼별 SQL 조각
    SELECT c.object_id, c.i, c.cat,
           N'        ' + v.vexpr + N' AS c' + n.si AS sel_item,
           REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
               CASE c.cat
                   WHEN 'C' THEN N'        CAST(NULL AS BIGINT) AS n{i}, CAST(NULL AS NVARCHAR(4000)) AS mn{i}, CAST(NULL AS NVARCHAR(4000)) AS mx{i}, CAST(NULL AS INT) AS ln{i}, CAST(NULL AS INT) AS lx{i}, CAST(NULL AS BIGINT) AS d{i}'
                   WHEN 'X' THEN N'        COUNT_BIG(CASE WHEN a.c{i} IS NULL THEN 1 END) AS n{i}, CAST(NULL AS NVARCHAR(4000)) AS mn{i}, CAST(NULL AS NVARCHAR(4000)) AS mx{i}, CAST(NULL AS INT) AS ln{i}, CAST(NULL AS INT) AS lx{i}, CAST(NULL AS BIGINT) AS d{i}'
                   ELSE          N'        COUNT_BIG(CASE WHEN a.c{i} IS NULL THEN 1 END) AS n{i}, LEFT(CONVERT(NVARCHAR(MAX), MIN(a.c{i}){fmt}), {len}) AS mn{i}, LEFT(CONVERT(NVARCHAR(MAX), MAX(a.c{i}){fmt}), {len}) AS mx{i}, {lmin} AS ln{i}, {lmax} AS lx{i}, {dfn}a.c{i}) AS d{i}'
               END,
               N'{lmin}', ISNULL(N'MIN(' + c.lexpr + N')', N'CAST(NULL AS INT)')),
               N'{lmax}', ISNULL(N'MAX(' + c.lexpr + N')', N'CAST(NULL AS INT)')),
               N'{i}', n.si), N'{fmt}', f.fmt), N'{len}', n.slen), N'{dfn}', n.dfn) AS agg_item,
           CONCAT(N'        (', n.si,
                  N', N''', REPLACE(c.col, N'''', N''''''),
                  N''', N''', REPLACE(c.typ, N'''', N''''''),
                  N''', agg.n', n.si, N', agg.mn', n.si, N', agg.mx', n.si,
                  N', agg.ln', n.si, N', agg.lx', n.si, N', agg.d', n.si, N', ',
                  CASE WHEN c.cat = 'C' THEN N'N''비영속 계산 컬럼: 부하 방지로 제외'''
                       WHEN c.cat = 'X' THEN N'N''통계 제외 타입: 행수·NULL만'''
                       WHEN c.is_lob = 1 THEN N'N''앞 4000자 기준'''
                       ELSE N'NULL' END,
                  N')') AS val_item,
           REPLACE(REPLACE(REPLACE(
               N'    SELECT {i} AS ord, (SELECT STRING_AGG(LEFT(CONVERT(NVARCHAR(MAX), x.v{fmt}), {len}), N'' | '') FROM (SELECT DISTINCT TOP (10) c{i} AS v FROM smp WHERE c{i} IS NOT NULL) AS x) AS sv',
               N'{i}', n.si), N'{fmt}', f.fmt), N'{len}', n.slen) AS union_item
    FROM cols AS c
    CROSS JOIN cfg
    CROSS APPLY (SELECT CAST(c.i AS NVARCHAR(10)) AS si,
                        CAST(cfg.max_len AS NVARCHAR(10)) AS slen,
                        CASE WHEN c.sampled = 0 THEN N'COUNT_BIG(DISTINCT ' ELSE N'APPROX_COUNT_DISTINCT(' END AS dfn) AS n
    CROSS APPLY (SELECT CASE WHEN c.cat = 'D' THEN N', 121'                       -- 날짜: yyyy-mm-dd hh:mi:ss.fff
                             WHEN c.base IN ('float', 'real') THEN N', 3'          -- 실수: 17자리 그대로 (반올림 없음)
                             WHEN c.base IN ('money', 'smallmoney') THEN N', 2'    -- 금액: 소수 4자리 그대로
                             ELSE N'' END AS fmt) AS f
    CROSS APPLY (SELECT CASE c.cat
            WHEN 'S' THEN REPLACE(N'CASE WHEN REPLACE(REPLACE(REPLACE(REPLACE(REPLACE({x}, CHAR(9), N''''), CHAR(10), N''''), CHAR(13), N''''), NCHAR(160), N''''), NCHAR(12288), N'''') = N'''' THEN NULL ELSE {x} END',
                                  N'{x}', c.expr)
            WHEN 'C' THEN NULL
            ELSE c.expr END AS vexpr) AS v
),
gen AS (    -- 테이블별로 조각 모으기 (~NL~ 은 나중에 줄바꿈으로 바뀜)
    SELECT tb.schema_name, tb.table_name, tb.obj, tb.row_count, tb.sampled, m.method, m.ts, l.*
    FROM tabs AS tb
    CROSS JOIN cfg
    CROSS APPLY (SELECT
            CASE WHEN tb.sampled = 1 THEN N'샘플(약 ' + CAST(cfg.sample_rows AS NVARCHAR(20)) + N'행) / 근사'
                 ELSE N'전수 / 정확' END AS method,
            CASE WHEN tb.sampled = 1 THEN N'TABLESAMPLE SYSTEM (' + CAST(cfg.sample_rows AS NVARCHAR(20)) + N' ROWS) ' ELSE N'' END AS ts
        ) AS m
    CROSS APPLY (SELECT
            COUNT(*) AS col_count,
            STRING_AGG(CASE WHEN f.cat <> 'C' THEN CAST(f.sel_item AS NVARCHAR(MAX)) END, N',~NL~')
                WITHIN GROUP (ORDER BY f.i) AS apply_list,
            STRING_AGG(CASE WHEN f.cat NOT IN ('C', 'X') THEN CAST(f.sel_item AS NVARCHAR(MAX)) END, N',~NL~')
                WITHIN GROUP (ORDER BY f.i) AS smp_list,
            STRING_AGG(CAST(f.agg_item AS NVARCHAR(MAX)), N',~NL~')
                WITHIN GROUP (ORDER BY f.i) AS agg_list,
            STRING_AGG(CAST(f.val_item AS NVARCHAR(MAX)), N',~NL~')
                WITHIN GROUP (ORDER BY f.i) AS val_list,
            STRING_AGG(CASE WHEN f.cat NOT IN ('C', 'X') THEN CAST(f.union_item AS NVARCHAR(MAX)) END, N'~NL~    UNION ALL~NL~')
                WITHIN GROUP (ORDER BY f.i) AS union_list
        FROM frag AS f
        WHERE f.object_id = tb.object_id
        ) AS l
)
SELECT g.schema_name AS [스키마],
       g.table_name  AS [테이블명],
       g.row_count   AS [전체행수],
       g.col_count   AS [컬럼수],
       g.method      AS [조회방식],
       (SELECT q.sql_text AS [processing-instruction(sql)] FOR XML PATH(''), TYPE) AS [실행할_SQL]
FROM gen AS g
CROSS JOIN cfg
CROSS APPLY (SELECT REPLACE(CONCAT(
        N'--~NL~',
        N'-- ', g.obj, N'  전체행수(메타)=', g.row_count, N'  조회방식=', g.method, N'~NL~',
        N'WITH smp AS (   -- 샘플값용: 앞쪽 ', cfg.sample_scan_rows, N'행만 읽음~NL~',
        N'    SELECT TOP (', cfg.sample_scan_rows, N')~NL~',
        ISNULL(g.smp_list, N'        1 AS c0'), N'~NL~',
        N'    FROM ', g.obj, CASE WHEN g.sampled = 1 THEN N' WITH (NOLOCK)' ELSE N'' END, N'~NL~',
        N'), agg AS (     -- 통계: 테이블 1회 스캔~NL~',
        N'    SELECT COUNT_BIG(*) AS cnt,~NL~',
        g.agg_list, N'~NL~',
        N'    FROM ', g.obj, N' AS src ', g.ts, CASE WHEN g.sampled = 1 THEN N'WITH (NOLOCK)' ELSE N'' END, N'~NL~',
        N'    CROSS APPLY (SELECT~NL~',
        ISNULL(g.apply_list, N'        1 AS c0'), N'~NL~',
        N'    ) AS a~NL~',
        N')~NL~',
        N'SELECT N''', REPLACE(g.schema_name, N'''', N''''''), N''' AS [스키마], N''',
                       REPLACE(g.table_name,  N'''', N''''''), N''' AS [테이블명],~NL~',
        N'       u.ord AS [컬럼순서], u.col AS [컬럼명], u.typ AS [타입],~NL~',
        N'       CAST(', CASE WHEN g.ts = N'' THEN N'agg.cnt'                    -- 전수 조회면 실제로 센 행수
                              ELSE ISNULL(CAST(g.row_count AS NVARCHAR(20)), N'NULL') END, N' AS BIGINT) AS [전체행수],~NL~',
        N'       agg.cnt AS [조회행수], u.nulls AS [NULL건수],~NL~',
        N'       CAST(100.0 * u.nulls / NULLIF(agg.cnt, 0) AS DECIMAL(5, 2)) AS [NULL비율(%)],~NL~',
        N'       u.mn AS [최소값], u.mx AS [최대값], u.ln AS [최소길이], u.lx AS [최대길이],~NL~',
        N'       u.dc AS [유니크값수], s.sv AS [샘플값],~NL~',
        N'       N''', g.method, N''' AS [조회방식], CAST(u.note AS NVARCHAR(200)) AS [비고]~NL~',
        N'FROM agg~NL~',
        N'CROSS APPLY (VALUES~NL~',
        g.val_list, N'~NL~',
        N') AS u (ord, col, typ, nulls, mn, mx, ln, lx, dc, note)~NL~',
        N'LEFT JOIN (~NL~',
        ISNULL(g.union_list, N'    SELECT 0 AS ord, CAST(NULL AS NVARCHAR(MAX)) AS sv'), N'~NL~',
        N') AS s ON s.ord = u.ord~NL~',
        N'ORDER BY u.ord~NL~',
        N'OPTION (MAXDOP 1, MAX_GRANT_PERCENT = 5);~NL~',
        N'--'), N'~NL~', NCHAR(10)) AS sql_text) AS q
ORDER BY g.schema_name, g.table_name;

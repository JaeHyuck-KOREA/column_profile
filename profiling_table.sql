/* =====================================================================
   컬럼 프로파일링 (조회 전용: 테이블을 만들거나 데이터를 바꾸지 않습니다)
   대상: Azure SQL Database / Managed Instance, SQL Server 2019 이상

   사용법: 아래 옵션을 필요한 만큼 바꾸고 실행
     SSMS    : F5
     DBeaver : 전체 선택(Ctrl+A) 후 Ctrl+Enter   ※ Alt+X는 안 됩니다

   결과: 모든 테이블의 컬럼별 통계가 결과 창 하나로 나옵니다.
         진행 상황과 테이블별 걸린 시간은 메시지 탭(DBeaver는 Output 패널)에 나옵니다.
   ===================================================================== */
SET NOCOUNT ON;

-- [1. 대상] -------------------------------------------------------------
--   테이블·컬럼 지정: 전체 N'%' / 하나 N'A' / 여러 개 N'A, B, C' / 패턴 N'TB_%'
--   여러 개는 쉼표·공백·줄바꿈 어느 것으로 구분해도 됩니다. 다른 스키마 테이블은 N'sales.TB_X'
DECLARE @Schema          SYSNAME       = N'dbo';     -- 스키마. 전체는 N'%'
DECLARE @Tables          NVARCHAR(MAX) = N'%';       -- 테이블
DECLARE @ExcludeTables   NVARCHAR(MAX) = NULL;       -- 제외할 테이블 (목록 또는 패턴 하나). NULL = 제외 없음
DECLARE @Columns         NVARCHAR(MAX) = N'%';       -- 볼 컬럼 (예: N'CUST_ID, ORDER_NO' 또는 N'%_ID')

-- [2. 읽는 범위·정확도] --------------------------------------------------
--   기본값(1만 건 샘플 + 유니크 정확 + 긴 텍스트는 NULL 수만)은 테이블당 많아야 1만 건 안팎만 읽어서 가볍습니다.
--   테이블 전체 기준의 정확한 값이 필요하면 업무 외 시간에 @MaxReadRows = NULL 로 바꾸고,
--   큰 테이블이면 @ExactDistinct = 0 (유니크만 근사)도 같이 고려하세요.
DECLARE @MaxReadRows     BIGINT        = 10000;     -- 이보다 큰 테이블은 약 이만큼만 샘플로 읽고 그 샘플 기준으로 계산. NULL = 전부 읽음(무거움)
DECLARE @ExactDistinct   BIT           = 1;         -- 유니크값수: 1 = 정확히 셈 / 0 = 근사(빠름, 오차 약 2%)
DECLARE @LobChars        INT           = 0;         -- 긴 텍스트(max, text) 컬럼: 0 = NULL 수만(빠름) / N = 앞 N자만 사용(예: 200) / NULL = 전체 내용(매우 무거움)
DECLARE @NoLock          BIT           = 0;         -- 1 = 잠금 없이 읽기(WITH NOLOCK, 변경 중인 데이터는 약간 틀릴 수 있음) / 0 = 커밋된 데이터만

-- [3. 부하 제어] ---------------------------------------------------------
DECLARE @MaxDop          INT           = 1;         -- 쿼리당 CPU 코어 수. 1 = 병렬 없음
DECLARE @MaxGrantPercent INT           = 5;         -- 쿼리당 메모리 상한(%). 낮으면 tempdb를 더 쓰고, 높으면 메모리를 더 씀. NULL = 서버 기본값
DECLARE @LockTimeoutSec  INT           = 5;         -- 잠금을 이 초 넘게 기다리면 그 테이블은 건너뜀
DECLARE @DelaySec        INT           = 2;         -- 테이블 사이 쉬는 초

-- [4. 결과] --------------------------------------------------------------
DECLARE @SampleValues    INT           = 10;        -- 컬럼별 샘플값 개수. 0 = 샘플값 안 뽑음
DECLARE @SampleDistinct  BIT           = 1;         -- 샘플값: 1 = 서로 다른 값만 / 0 = 중복 포함
DECLARE @SampleScanRows  INT           = 1000;      -- 샘플값을 뽑을 때 읽는 앞쪽 행수
DECLARE @MaxLen          INT           = 100;       -- 최소/최대/샘플값 표시 최대 글자수
DECLARE @ShowEachTable   BIT           = 0;         -- 1 = 테이블이 끝날 때마다 그 결과도 따로 보여줌
DECLARE @DryRun          BIT           = 0;         -- 1 = 대상 테이블 목록·행수만 보고 끝 (테이블을 읽지 않음)

-- ===== 아래는 수정하지 마세요 ===========================================

-- ===== 버전 확인: Azure SQL 또는 SQL Server 2019 이상 =====
IF CAST(SERVERPROPERTY('EngineEdition') AS INT) NOT IN (5, 8)
   AND CAST(PARSENAME(CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(128)), 4) AS INT) < 15
BEGIN
    RAISERROR(N'Azure SQL Database / Managed Instance 또는 SQL Server 2019 이상에서만 동작합니다.', 16, 1);
    RETURN;
END;

-- ===== 세션 옵션 (권한 불필요, 이 접속에만 적용) =====
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;  -- 커밋된 데이터만 (@NoLock = 1 이면 테이블마다 WITH (NOLOCK))
SET LOCK_TIMEOUT 5000;                           -- 메타데이터 조회용 (테이블 조회는 @LockTimeoutSec 사용)
SET DEADLOCK_PRIORITY LOW;                       -- 교착이 생기면 이 세션이 먼저 양보

-- ===== 대상 지정 해석: % 가 있으면 패턴, 없으면 이름 목록 (쉼표·세미콜론·공백·줄바꿈 구분, 대괄호 제거) =====
DECLARE @tPat  BIT = CASE WHEN CHARINDEX(N'%', ISNULL(@Tables, N'')) > 0 THEN 1 ELSE 0 END;
DECLARE @tList NVARCHAR(MAX) = N',' + REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(@Tables, N''),
            N' ', N','), NCHAR(9), N','), NCHAR(10), N','), NCHAR(13), N','), N';', N','), N'[', N''), N']', N'') + N',';
DECLARE @xPat  BIT = CASE WHEN CHARINDEX(N'%', ISNULL(@ExcludeTables, N'')) > 0 THEN 1 ELSE 0 END;
DECLARE @xList NVARCHAR(MAX) =
    CASE WHEN NULLIF(LTRIM(RTRIM(ISNULL(@ExcludeTables, N''))), N'') IS NULL THEN NULL
         ELSE N',' + REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(@ExcludeTables,
            N' ', N','), NCHAR(9), N','), NCHAR(10), N','), NCHAR(13), N','), N';', N','), N'[', N''), N']', N'') + N',' END;
DECLARE @cAll  BIT = CASE WHEN NULLIF(LTRIM(RTRIM(ISNULL(@Columns, N''))), N'') IS NULL
                            OR LTRIM(RTRIM(@Columns)) = N'%' THEN 1 ELSE 0 END;
DECLARE @cPat  BIT = CASE WHEN CHARINDEX(N'%', ISNULL(@Columns, N'')) > 0 THEN 1 ELSE 0 END;
DECLARE @cList NVARCHAR(MAX) = N',' + REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(ISNULL(@Columns, N''),
            N' ', N','), NCHAR(9), N','), NCHAR(10), N','), NCHAR(13), N','), N';', N','), N'[', N''), N']', N'') + N',';

-- ===== 결과 합치기 가능 여부: OPENJSON은 DB 호환성 수준 130 이상에서만 동작 =====
DECLARE @compat INT = (SELECT compatibility_level FROM sys.databases WHERE name = DB_NAME());
DECLARE @CanCombine BIT = CASE WHEN @compat >= 130 THEN 1 ELSE 0 END;
IF @CanCombine = 0
    RAISERROR(N'DB 호환성 수준이 %d 이라 결과를 하나로 합칠 수 없습니다. 테이블마다 결과가 따로 나옵니다.', 0, 1, @compat) WITH NOWAIT;

-- ===== 대상 테이블 확인 (메타데이터만 읽음) =====
DECLARE @tcnt INT, @trows BIGINT, @msg NVARCHAR(2000);
SELECT @tcnt = COUNT(*), @trows = SUM(r.row_count)
FROM sys.tables  AS t
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
CROSS APPLY (SELECT SUM(p.rows) AS row_count FROM sys.partitions AS p
              WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS r
WHERE t.is_ms_shipped = 0 AND t.is_external = 0
  AND (   (@tPat = 1 AND (s.name = @Schema OR (CHARINDEX(N'%', @Schema) > 0 AND s.name LIKE @Schema)) AND t.name LIKE @Tables)
       OR (@tPat = 0 AND (CHARINDEX(N',' + s.name + N'.' + t.name + N',', @tList) > 0
                          OR ((s.name = @Schema OR (CHARINDEX(N'%', @Schema) > 0 AND s.name LIKE @Schema))
                              AND CHARINDEX(N',' + t.name + N',', @tList) > 0))))
  AND (@xList IS NULL
       OR NOT (   (@xPat = 1 AND t.name LIKE @ExcludeTables)
               OR (@xPat = 0 AND (CHARINDEX(N',' + s.name + N'.' + t.name + N',', @xList) > 0
                                  OR CHARINDEX(N',' + t.name + N',', @xList) > 0))));

IF @tcnt = 0
BEGIN
    RAISERROR(N'조건에 맞는 테이블이 없습니다. 스키마·테이블 이름과 SELECT 권한을 확인하세요.', 16, 1);
    RETURN;
END;

SET @msg = CONCAT(N'대상: ', @tcnt, N'개 테이블, 전체 약 ', @trows, N'행');
RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;

-- ===== 미리보기 모드: 대상 목록만 보여주고 끝 =====
IF @DryRun = 1
BEGIN
    SELECT s.name AS [스키마],
           t.name AS [테이블명],
           r.row_count AS [전체행수],
           (SELECT COUNT(*) FROM sys.columns AS c
             WHERE c.object_id = t.object_id
               AND (@cAll = 1 OR (@cPat = 1 AND c.name LIKE @Columns)
                    OR (@cPat = 0 AND CHARINDEX(N',' + c.name + N',', @cList) > 0))) AS [대상컬럼수],
           CASE WHEN @MaxReadRows IS NOT NULL AND r.row_count > @MaxReadRows
                THEN N'샘플 약 ' + CAST(@MaxReadRows AS NVARCHAR(20)) + N'행'
                ELSE N'전수' END
         + CASE WHEN @ExactDistinct = 1 THEN N'' ELSE N', 유니크 근사' END AS [조회방식]
    FROM sys.tables  AS t
    JOIN sys.schemas AS s ON s.schema_id = t.schema_id
    CROSS APPLY (SELECT SUM(p.rows) AS row_count FROM sys.partitions AS p
                  WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS r
    WHERE t.is_ms_shipped = 0 AND t.is_external = 0
      AND (   (@tPat = 1 AND (s.name = @Schema OR (CHARINDEX(N'%', @Schema) > 0 AND s.name LIKE @Schema)) AND t.name LIKE @Tables)
           OR (@tPat = 0 AND (CHARINDEX(N',' + s.name + N'.' + t.name + N',', @tList) > 0
                              OR ((s.name = @Schema OR (CHARINDEX(N'%', @Schema) > 0 AND s.name LIKE @Schema))
                                  AND CHARINDEX(N',' + t.name + N',', @tList) > 0))))
      AND (@xList IS NULL
           OR NOT (   (@xPat = 1 AND t.name LIKE @ExcludeTables)
                   OR (@xPat = 0 AND (CHARINDEX(N',' + s.name + N'.' + t.name + N',', @xList) > 0
                                      OR CHARINDEX(N',' + t.name + N',', @xList) > 0))))
    ORDER BY s.name, t.name;

    RAISERROR(N'미리보기만 했습니다. 실제로 실행하려면 @DryRun = 0 으로 바꾸세요.', 0, 1) WITH NOWAIT;
    RETURN;
END;

-- ===== 동적 SQL 템플릿 =====
--   컬럼 분류 cat: S 문자 / D 날짜 / N 숫자·bit·GUID / B 이진(binary, varbinary(n)) / X 통계 제외(행수·NULL만) / C 비영속 계산 컬럼(제외)
DECLARE
    -- 공백만 있는 값은 NULL 취급: 공백·탭·줄바꿈·NBSP·전각공백이 아닌 글자가 하나도 없으면 NULL
    --   (첫 번째로 공백이 아닌 글자를 찾으면 바로 끝나서, 긴 텍스트도 빠름)
    @tplBlank NVARCHAR(MAX) =
        N'CASE WHEN {x} NOT LIKE N''%[^ '' + NCHAR(9) + NCHAR(10) + NCHAR(13) + NCHAR(160) + NCHAR(12288) + N'']%'' THEN NULL ELSE {x} END',
    @tplAgg NVARCHAR(MAX) =
        N'COUNT_BIG(CASE WHEN a.v{i} IS NULL THEN 1 END) AS n{i}, '
      + N'LEFT(CONVERT(NVARCHAR(MAX), MIN(a.v{i}){fmt}), @len) AS mn{i}, '
      + N'LEFT(CONVERT(NVARCHAR(MAX), MAX(a.v{i}){fmt}), @len) AS mx{i}, '
      + N'{lmin} AS ln{i}, {lmax} AS lx{i}, '
      + N'{dfn}a.v{i}) AS d{i}',
    @tplAggX NVARCHAR(MAX) =
        N'COUNT_BIG(CASE WHEN a.v{i} IS NULL THEN 1 END) AS n{i}, '
      + N'CAST(NULL AS NVARCHAR(4000)) AS mn{i}, CAST(NULL AS NVARCHAR(4000)) AS mx{i}, '
      + N'CAST(NULL AS INT) AS ln{i}, CAST(NULL AS INT) AS lx{i}, CAST(NULL AS BIGINT) AS d{i}',
    @tplAggC NVARCHAR(MAX) =
        N'CAST(NULL AS BIGINT) AS n{i}, '
      + N'CAST(NULL AS NVARCHAR(4000)) AS mn{i}, CAST(NULL AS NVARCHAR(4000)) AS mx{i}, '
      + N'CAST(NULL AS INT) AS ln{i}, CAST(NULL AS INT) AS lx{i}, CAST(NULL AS BIGINT) AS d{i}',
    @tplVal NVARCHAR(MAX) =
        N'({i}, N''{col}'', N''{type}'', g.n{i}, g.mn{i}, g.mx{i}, g.ln{i}, g.lx{i}, g.d{i}, {note})',
    -- 샘플값: 앞쪽 @smpRows 행을 한 번만 읽어서 모든 컬럼의 샘플값을 같이 뽑음
    @tplSmp NVARCHAR(MAX) = N'SELECT z.ord, STRING_AGG(LEFT(z.val, @len), N'' | '') AS smp
      FROM (SELECT p.ord, p.val, ROW_NUMBER() OVER (PARTITION BY p.ord ORDER BY (SELECT NULL)) AS rn
            FROM (SELECT {sdist}up.ord, up.val
                  FROM (SELECT TOP (@smpRows) {smpcols} FROM {obj}{hint}) AS s
                  CROSS APPLY (VALUES {smpvals}) AS up (ord, val)
                  WHERE up.val IS NOT NULL) AS p) AS z
      WHERE z.rn <= @smpN
      GROUP BY z.ord',
    @tplTable NVARCHAR(MAX) = N'SELECT N''{s}'' AS schema_name, N''{t}'' AS table_name,
       u.ord AS col_order, u.col AS column_name, u.typ AS data_type,
       CAST({rows} AS BIGINT) AS total_rows, g.cnt AS scanned_rows, u.nulls AS null_count,
       CAST(100.0 * u.nulls / NULLIF(g.cnt, 0) AS DECIMAL(5, 2)) AS null_pct,
       u.dc AS distinct_count,
       CASE WHEN g.cnt = 0 OR u.dc IS NULL OR u.nulls IS NULL THEN NULL
            WHEN u.nulls = 0 AND u.dc >= g.cnt * {pkratio} THEN N''{pkyes}''
            ELSE N''N'' END AS pk_candidate,
       u.mn AS min_value, u.mx AS max_value, u.ln AS min_len, u.lx AS max_len,
       sm.smp AS sample_values,
       N''{method}'' AS method, CAST(u.note AS NVARCHAR(200)) AS note
FROM (SELECT COUNT_BIG(*) AS cnt, {agg}
      FROM {obj} AS src {tablesample}
      CROSS APPLY (SELECT {apply}) AS a) AS g
CROSS APPLY (VALUES {values}) AS u (ord, col, typ, nulls, mn, mx, ln, lx, dc, note)
LEFT JOIN ({unions}) AS sm ON sm.ord = u.ord';

-- 결과 컬럼 (한글 이름): 호환성 수준이 낮을 때 테이블별로 바로 보여줄 때 사용
DECLARE @directCols NVARCHAR(MAX) = N'q.schema_name AS [스키마], q.table_name AS [테이블명], q.col_order AS [컬럼순서],
       q.column_name AS [컬럼명], q.data_type AS [타입], q.total_rows AS [전체행수], q.scanned_rows AS [조회행수],
       q.null_count AS [NULL건수], q.null_pct AS [NULL비율(%)], q.distinct_count AS [유니크값수],
       q.pk_candidate AS [PK후보],
       q.min_value AS [최소값], q.max_value AS [최대값], q.min_len AS [최소길이], q.max_len AS [최대길이],
       q.sample_values AS [샘플값], q.method AS [조회방식], q.note AS [비고]';

-- 결과 표시용: 쌓아 둔 JSON을 표로 펼침
DECLARE @showSql NVARCHAR(MAX) = N'SELECT * FROM OPENJSON(@j) WITH (
    [스키마]       NVARCHAR(128)  ''$.schema_name'',
    [테이블명]     NVARCHAR(128)  ''$.table_name'',
    [컬럼순서]     INT            ''$.col_order'',
    [컬럼명]       NVARCHAR(128)  ''$.column_name'',
    [타입]         NVARCHAR(128)  ''$.data_type'',
    [전체행수]     BIGINT         ''$.total_rows'',
    [조회행수]     BIGINT         ''$.scanned_rows'',
    [NULL건수]     BIGINT         ''$.null_count'',
    [NULL비율(%)]  DECIMAL(5, 2)  ''$.null_pct'',
    [유니크값수]   BIGINT         ''$.distinct_count'',
    [PK후보]       NVARCHAR(30)   ''$.pk_candidate'',
    [최소값]       NVARCHAR(MAX)  ''$.min_value'',
    [최대값]       NVARCHAR(MAX)  ''$.max_value'',
    [최소길이]     BIGINT         ''$.min_len'',
    [최대길이]     BIGINT         ''$.max_len'',
    [샘플값]       NVARCHAR(MAX)  ''$.sample_values'',
    [조회방식]     NVARCHAR(100)  ''$.method'',
    [비고]         NVARCHAR(4000) ''$.note''
) AS r
ORDER BY [스키마], [테이블명], [컬럼순서];';

-- ===== 실행 옵션 정리 =====
DECLARE @s SYSNAME = N'', @t SYSNAME = N'', @ns SYSNAME, @nt SYSNAME, @oid INT, @rows BIGINT, @k INT = 0, @errs INT = 0,
        @sampled BIT, @obj NVARCHAR(600), @ts NVARCHAR(200), @hint NVARCHAR(30), @method NVARCHAR(100),
        @pkratio NVARCHAR(10), @pkyes NVARCHAR(30),
        @apply NVARCHAR(MAX), @agg NVARCHAR(MAX), @values NVARCHAR(MAX), @unions NVARCHAR(MAX),
        @smpcols NVARCHAR(MAX), @smpvals NVARCHAR(MAX),
        @one NVARCHAR(MAX), @all NVARCHAR(MAX), @sql NVARCHAR(MAX), @failed NVARCHAR(MAX),
        @j NVARCHAR(MAX), @tstart DATETIME2, @start DATETIME2 = SYSDATETIME(),
        @delay CHAR(8), @prefix NVARCHAR(100), @opt NVARCHAR(100), @smpN INT,
        @dfn NVARCHAR(50) = CASE WHEN @ExactDistinct = 1 THEN N'COUNT_BIG(DISTINCT ' ELSE N'APPROX_COUNT_DISTINCT(' END,
        @sdist NVARCHAR(20) = CASE WHEN @SampleDistinct = 1 THEN N'DISTINCT ' ELSE N'' END;

SET @hint   = CASE WHEN @NoLock = 1 THEN N' WITH (NOLOCK)' ELSE N'' END;
SET @smpN   = CASE WHEN ISNULL(@SampleValues, 0) > 0 THEN @SampleValues ELSE 0 END;
SET @delay  = CONVERT(CHAR(8), DATEADD(SECOND, ISNULL(@DelaySec, 0), 0), 108);
SET @prefix = N'SET LOCK_TIMEOUT '
            + CAST(CASE WHEN ISNULL(@LockTimeoutSec, 5) < 0 THEN -1 ELSE ISNULL(@LockTimeoutSec, 5) * 1000 END AS NVARCHAR(20))
            + N';' + NCHAR(10);
SET @opt    = N'OPTION (MAXDOP ' + CAST(ISNULL(@MaxDop, 1) AS NVARCHAR(10))
            + CASE WHEN @MaxGrantPercent > 0 THEN N', MAX_GRANT_PERCENT = ' + CAST(@MaxGrantPercent AS NVARCHAR(10)) ELSE N'' END
            + N')';

-- ===== 테이블별 실행 (스키마명, 테이블명 순) =====
WHILE 1 = 1
BEGIN
    SET @oid = NULL;
    SELECT TOP (1) @oid = t.object_id, @ns = s.name, @nt = t.name,
           @rows = (SELECT SUM(p.rows) FROM sys.partitions AS p
                     WHERE p.object_id = t.object_id AND p.index_id IN (0, 1))
    FROM sys.tables  AS t
    JOIN sys.schemas AS s ON s.schema_id = t.schema_id
    WHERE t.is_ms_shipped = 0 AND t.is_external = 0
      AND (   (@tPat = 1 AND (s.name = @Schema OR (CHARINDEX(N'%', @Schema) > 0 AND s.name LIKE @Schema)) AND t.name LIKE @Tables)
           OR (@tPat = 0 AND (CHARINDEX(N',' + s.name + N'.' + t.name + N',', @tList) > 0
                              OR ((s.name = @Schema OR (CHARINDEX(N'%', @Schema) > 0 AND s.name LIKE @Schema))
                                  AND CHARINDEX(N',' + t.name + N',', @tList) > 0))))
      AND (@xList IS NULL
           OR NOT (   (@xPat = 1 AND t.name LIKE @ExcludeTables)
                   OR (@xPat = 0 AND (CHARINDEX(N',' + s.name + N'.' + t.name + N',', @xList) > 0
                                      OR CHARINDEX(N',' + t.name + N',', @xList) > 0))))
      AND (s.name > @s OR (s.name = @s AND t.name > @t))
    ORDER BY s.name, t.name;

    IF @oid IS NULL BREAK;
    SELECT @s = @ns, @t = @nt, @k += 1;
    SET @obj = QUOTENAME(@s) + N'.' + QUOTENAME(@t);

    -- 이 테이블을 샘플로 읽을지 전체를 읽을지
    SET @sampled = CASE WHEN @MaxReadRows IS NOT NULL AND @rows > @MaxReadRows THEN 1 ELSE 0 END;
    SET @ts      = CASE WHEN @sampled = 1 THEN N'TABLESAMPLE SYSTEM (' + CAST(@MaxReadRows AS NVARCHAR(20)) + N' ROWS)' ELSE N'' END
                 + @hint;
    SET @method  = CASE WHEN @sampled = 1 THEN N'샘플 약 ' + CAST(@MaxReadRows AS NVARCHAR(20)) + N'행' ELSE N'전수' END
                 + CASE WHEN @ExactDistinct = 1 THEN N'' ELSE N', 유니크 근사' END;
    -- PK 후보 판정: NULL 0건이고 유니크값수 = 조회행수 (근사면 97% 이상)
    SET @pkratio = CASE WHEN @ExactDistinct = 1 THEN N'1' ELSE N'0.97' END;
    SET @pkyes   = CASE WHEN @ExactDistinct = 1 AND @sampled = 0 THEN N'Y'
                        WHEN @ExactDistinct = 1 THEN N'Y(샘플 기준)'
                        WHEN @sampled = 0 THEN N'Y?(근사)'
                        ELSE N'Y?(샘플·근사)' END;

    -- 컬럼별 식 만들기 (메타데이터만 읽음)
    SELECT @apply = NULL, @agg = NULL, @values = NULL, @unions = NULL, @smpcols = NULL, @smpvals = NULL;
    SELECT
        @apply  = STRING_AGG(CASE WHEN d.cat <> 'C'
                      THEN CAST(d.vexpr + N' AS v' + d.si AS NVARCHAR(MAX)) END, N', ')
                      WITHIN GROUP (ORDER BY d.i),
        @agg    = STRING_AGG(CAST(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(
                      CASE d.cat WHEN 'C' THEN @tplAggC WHEN 'X' THEN @tplAggX ELSE @tplAgg END,
                      N'{lmin}', ISNULL(N'MIN(' + d.lexpr + N')', N'CAST(NULL AS INT)')),
                      N'{lmax}', ISNULL(N'MAX(' + d.lexpr + N')', N'CAST(NULL AS INT)')),
                      N'{i}', d.si), N'{fmt}', d.fmt), N'{dfn}', @dfn) AS NVARCHAR(MAX)), N', ')
                      WITHIN GROUP (ORDER BY d.i),
        @values = STRING_AGG(CAST(REPLACE(REPLACE(REPLACE(REPLACE(@tplVal,
                      N'{i}', d.si),
                      N'{note}', d.note),
                      N'{type}', REPLACE(d.typ, N'''', N'''''')),
                      N'{col}', REPLACE(d.col, N'''', N'''''')) AS NVARCHAR(MAX)), N', ')
                      WITHIN GROUP (ORDER BY d.i),
        @smpcols = STRING_AGG(CASE WHEN d.cat NOT IN ('C', 'X') AND @smpN > 0
                      THEN CAST(d.vexpr + N' AS v' + d.si AS NVARCHAR(MAX)) END, N', ')
                      WITHIN GROUP (ORDER BY d.i),
        @smpvals = STRING_AGG(CASE WHEN d.cat NOT IN ('C', 'X') AND @smpN > 0
                      THEN CAST(N'(' + d.si + N', CONVERT(NVARCHAR(MAX), s.v' + d.si + d.fmt + N'))' AS NVARCHAR(MAX)) END, N', ')
                      WITHIN GROUP (ORDER BY d.i)
    FROM (
        SELECT ROW_NUMBER() OVER (ORDER BY c.column_id) AS i,
               CAST(ROW_NUMBER() OVER (ORDER BY c.column_id) AS NVARCHAR(10)) AS si,
               c.name  AS col,
               ty.name + CASE   -- 타입에 길이 표시: nvarchar(max), varchar(50), decimal(18,2) 등
                   WHEN b.base IN ('varchar', 'char', 'varbinary', 'binary')
                        THEN N'(' + CASE WHEN c.max_length = -1 THEN N'max' ELSE CAST(c.max_length AS NVARCHAR(10)) END + N')'
                   WHEN b.base IN ('nvarchar', 'nchar')
                        THEN N'(' + CASE WHEN c.max_length = -1 THEN N'max' ELSE CAST(c.max_length / 2 AS NVARCHAR(10)) END + N')'
                   WHEN b.base IN ('decimal', 'numeric')
                        THEN N'(' + CAST(c.precision AS NVARCHAR(10)) + N',' + CAST(c.scale AS NVARCHAR(10)) + N')'
                   ELSE N'' END AS typ,
               k.cat,
               CASE k.cat WHEN 'S' THEN REPLACE(@tplBlank, N'{x}', x.expr)
                          WHEN 'C' THEN NULL
                          ELSE x.expr END AS vexpr,
               CASE WHEN k.cat = 'D' THEN N', 121'                                -- 날짜: 년-월-일 시각 (스타일 121)
                    WHEN b.base IN ('float', 'real') THEN N', 3'                   -- 실수: 17자리 그대로 (반올림 없음)
                    WHEN b.base IN ('money', 'smallmoney') THEN N', 2'             -- 금액: 소수 4자리 그대로
                    WHEN k.cat = 'B' THEN N', 1'                                   -- 이진: 0x... 16진수
                    ELSE N'' END AS fmt,
               -- 길이: 문자형은 글자 수, 이진은 바이트 수, 정수·소수형은 문자로 바꾼 자릿수, 그 밖의 타입은 NULL
               CASE WHEN k.cat = 'S' THEN N'LEN(a.v{i})'
                    WHEN k.cat = 'B' THEN N'DATALENGTH(a.v{i})'                    -- 이진: 바이트 수
                    WHEN k.cat = 'N' AND b.base IN ('tinyint', 'smallint', 'int', 'bigint', 'decimal', 'numeric')
                         THEN N'LEN(CONVERT(NVARCHAR(50), a.v{i}))'
                    END AS lexpr,
               CASE WHEN k.cat = 'C' THEN N'N''비영속 계산 컬럼: 부하 방지로 제외'''
                    WHEN k.cat = 'X' AND L.is_lob = 1 THEN N'N''긴 텍스트: NULL 수만'''
                    WHEN k.cat = 'X' THEN N'N''통계 제외 타입: 행수·NULL만'''
                    WHEN L.is_lob = 1 AND @LobChars IS NOT NULL
                         THEN N'N''앞 ' + CAST(@LobChars AS NVARCHAR(10)) + N'자 기준'''
                    ELSE N'NULL' END AS note
        FROM sys.columns AS c
        JOIN sys.types   AS ty ON ty.user_type_id = c.user_type_id
        LEFT JOIN sys.computed_columns AS cc
               ON cc.object_id = c.object_id AND cc.column_id = c.column_id
        CROSS APPLY (SELECT CASE WHEN ty.is_assembly_type = 1 THEN ty.name
                                 ELSE TYPE_NAME(c.system_type_id) END AS base) AS b
        CROSS APPLY (SELECT CASE WHEN b.base IN ('text', 'ntext')
                                   OR (b.base IN ('varchar', 'nvarchar') AND c.max_length = -1)
                                 THEN 1 ELSE 0 END AS is_lob) AS L
        CROSS APPLY (SELECT CASE
                WHEN cc.is_persisted = 0 THEN 'C'
                WHEN c.is_column_set = 1 THEN 'X'
                WHEN L.is_lob = 1 AND @LobChars = 0 THEN 'X'
                WHEN b.base IN ('binary', 'varbinary') AND c.max_length <> -1 THEN 'B'
                WHEN b.base IN ('char', 'varchar', 'nchar', 'nvarchar', 'text', 'ntext') THEN 'S'
                WHEN b.base IN ('date', 'datetime', 'datetime2', 'smalldatetime', 'datetimeoffset', 'time') THEN 'D'
                WHEN b.base IN ('tinyint', 'smallint', 'int', 'bigint', 'decimal', 'numeric', 'float', 'real',
                                'money', 'smallmoney', 'bit', 'uniqueidentifier') THEN 'N'
                ELSE 'X' END AS cat) AS k
        CROSS APPLY (SELECT CASE
                WHEN k.cat = 'S' AND L.is_lob = 1 AND @LobChars IS NULL
                     THEN N'CAST(' + QUOTENAME(c.name) + N' AS NVARCHAR(MAX))'
                WHEN k.cat = 'S' AND L.is_lob = 1
                     THEN N'CAST(SUBSTRING(' + QUOTENAME(c.name) + N', 1, ' + CAST(@LobChars AS NVARCHAR(10)) + N') AS NVARCHAR('
                        + CASE WHEN @LobChars <= 4000 THEN CAST(@LobChars AS NVARCHAR(10)) ELSE N'MAX' END + N'))'
                WHEN b.base = 'bit'
                     THEN N'CAST(' + QUOTENAME(c.name) + N' AS TINYINT)'
                ELSE QUOTENAME(c.name) END AS expr) AS x
        WHERE c.object_id = @oid
    ) AS d
    WHERE @cAll = 1
       OR (@cPat = 1 AND d.col LIKE @Columns)
       OR (@cPat = 0 AND CHARINDEX(N',' + d.col + N',', @cList) > 0);

    SET @msg = CONCAT(N'[', @k, N'/', @tcnt, N'] ', @obj, N'  rows=', @rows, N'  ', @method);
    RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;

    IF @agg IS NULL
    BEGIN
        RAISERROR(N'    -> 지정한 컬럼이 없어 건너뜀', 0, 1) WITH NOWAIT;
    END
    ELSE
    BEGIN
        SET @one = REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(@tplTable,
                       N'{method}', @method),
                       N'{pkratio}', @pkratio),
                       N'{pkyes}', @pkyes),
                       N'{rows}', CASE WHEN @sampled = 0 THEN N'g.cnt'      -- 전수 조회면 실제로 센 행수
                                       ELSE ISNULL(CAST(@rows AS NVARCHAR(20)), N'NULL') END),
                       N'{tablesample}', @ts),
                       N'{agg}', @agg),
                       N'{s}', REPLACE(@s, N'''', N'''''')),
                       N'{t}', REPLACE(@t, N'''', N'''''')),
                       N'{obj}', @obj),
                       N'{apply}', ISNULL(@apply, N'1 AS v0')),
                       N'{values}', @values);
        SET @unions = CASE WHEN @smpcols IS NULL THEN N'SELECT 0 AS ord, CAST(NULL AS NVARCHAR(MAX)) AS smp'
                           ELSE REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(@tplSmp,
                                    N'{sdist}', @sdist),
                                    N'{hint}', @hint),
                                    N'{obj}', @obj),
                                    N'{smpvals}', @smpvals),
                                    N'{smpcols}', @smpcols) END;
        SET @one = REPLACE(@one, N'{unions}', @unions);

        -- 테이블 결과를 JSON 문자열로 받아 변수(@all)에 쌓음 (테이블을 만들지 않음)
        IF @CanCombine = 1
            SET @sql = @prefix + N'SELECT @j = (' + @one + N'
FOR JSON PATH, INCLUDE_NULL_VALUES)
' + @opt + N';';
        ELSE   -- 호환성 수준이 낮으면 테이블 결과를 바로 보여줌
            SET @sql = @prefix + N'SELECT ' + @directCols + N'
FROM (' + @one + N') AS q
ORDER BY q.col_order
' + @opt + N';';

        SELECT @j = NULL, @tstart = SYSDATETIME();
        BEGIN TRY
            EXEC sp_executesql @sql, N'@len INT, @smpRows INT, @smpN INT, @j NVARCHAR(MAX) OUTPUT',
                 @MaxLen, @SampleScanRows, @smpN, @j OUTPUT;
            SET @msg = CONCAT(N'    -> 완료 (', DATEDIFF(SECOND, @tstart, SYSDATETIME()), N'초)');
            RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
        END TRY
        BEGIN CATCH
            SET @errs += 1;
            SET @failed = CONCAT(@failed + N', ', @obj);
            SET @msg = CONCAT(N'    -> 오류, 건너뜀 (', DATEDIFF(SECOND, @tstart, SYSDATETIME()), N'초): ', ERROR_MESSAGE());
            RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
            -- 실패한 테이블도 결과에 한 줄로 남김
            SET @j = (SELECT @s AS schema_name, @t AS table_name, @rows AS total_rows, @method AS method,
                             N'[오류] ' + ERROR_MESSAGE() AS note
                      FOR JSON PATH, INCLUDE_NULL_VALUES);
        END CATCH;

        IF @j IS NOT NULL AND @CanCombine = 1
        BEGIN
            SET @all = CASE WHEN @all IS NULL THEN @j
                            ELSE LEFT(@all, LEN(@all) - 1) + N',' + STUFF(@j, 1, 1, N'') END;
            IF @ShowEachTable = 1
                EXEC sp_executesql @showSql, N'@j NVARCHAR(MAX)', @j;
        END;
    END;

    IF @k < @tcnt AND ISNULL(@DelaySec, 0) > 0 WAITFOR DELAY @delay;
END;

-- ===== 결과: 모든 테이블을 결과 창 하나로 =====
IF @all IS NOT NULL AND @CanCombine = 1
    EXEC sp_executesql @showSql, N'@j NVARCHAR(MAX)', @all;

SET @msg = CONCAT(N'완료: ', @k, N'개 테이블, 오류 ', @errs, N'건, ', DATEDIFF(SECOND, @start, SYSDATETIME()), N'초',
                  CASE WHEN @failed IS NOT NULL THEN N'  / 실패: ' + @failed END);
RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;

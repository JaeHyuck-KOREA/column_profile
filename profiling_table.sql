/* =====================================================================
   [1] 컬럼 프로파일링 - 바로 실행 (조회 권한 전용)
   대상: Azure SQL Database / Managed Instance, SQL Server 2019 이상

   ★ 사용법: 아래 @Schema, @Table 두 줄만 바꾸고 F5
       테이블 하나     @Schema = N'dbo'   @Table = N'TB_CUSTOMER'
       스키마 전체     @Schema = N'dbo'   @Table = N'%'
       DB 전체         @Schema = N'%'     @Table = N'%'
       이름 일부       @Schema = N'dbo'   @Table = N'TB_CUST%'
     % 가 없으면 정확히 같은 이름만, % 가 있으면 패턴(LIKE)으로 찾습니다.

   ★ 정확 / 샘플링은 @UseSampling 옵션으로 고릅니다.
       @UseSampling = 0  -> 모든 테이블을 전체 읽어 정확한 값
       @UseSampling = 1  -> @SampleOverRows 건 이상인 테이블만 샘플링(근사), 미만은 정확
     정확: 전체 스캔, 유니크 정확, 긴 텍스트 전체 길이, 커밋된 데이터만
     샘플: TABLESAMPLE로 약 @SampleRows행만, 유니크 근사(오차 약 2%), 긴 텍스트 앞 4000자, 잠금 없이(NOLOCK)
     결과의 [조회방식] 칸에 "전수 / 정확" 또는 "샘플(...) / 근사"로 표시됩니다.

   ★ SELECT만 실행합니다.
     테이블·임시테이블(#)·테이블변수를 만들지 않고, 어떤 데이터도 쓰지 않습니다.
     필요한 권한: 대상 테이블 SELECT (db_datareader 수준)

   뽑는 항목
     테이블명, 컬럼명, 컬럼순서, 전체 행수, NULL 비율(공백 포함),
     최소값, 최대값, 최소길이, 최대길이, 유니크값 개수, 샘플값(최대 10건)

   부하 줄이는 장치
     - 테이블은 한 번에 하나씩 차례로 처리, 테이블 사이 @DelaySec초 대기
     - 통계는 테이블 1회 스캔으로 모든 컬럼을 한꺼번에 집계
     - MAXDOP 1, 메모리 부여 상한 5%, 잠금 대기 5초
     - 샘플값은 앞쪽 일부 행에서만 뽑음
     - 비영속 계산 컬럼·외부 테이블은 제외
   ===================================================================== */
SET NOCOUNT ON;

-- ===== 대상 지정 =====
DECLARE @Schema         SYSNAME = N'dbo';          -- 스키마명, 전체는 N'%'
DECLARE @Table          SYSNAME = N'TB_CUSTOMER';  -- 테이블명, 스키마 전체는 N'%'

-- ===== 정확 / 샘플링 =====
DECLARE @UseSampling    BIT     = 1;        -- 0 = 모든 테이블 정확 / 1 = 아래 기준 이상만 샘플링
DECLARE @SampleOverRows BIGINT  = 1000000;  -- 샘플링 기준 행수 (이 건수 이상이면 샘플링)
DECLARE @SampleRows     INT     = 1000000;  -- 샘플링할 때 읽을 대략적 행수

-- ===== 실행 옵션 (보통은 그대로) =====
DECLARE @DryRun         BIT     = 0;        -- 1 = 대상 테이블·행수·조회방식 목록만 보고 끝 (테이블을 읽지 않음)
DECLARE @ExcludeFilter  SYSNAME = NULL;     -- 제외할 테이블 LIKE 패턴 (예: N'%_LOG'), NULL = 제외 없음
DECLARE @OneResult      BIT     = 0;        -- 0 = 테이블마다 결과 창 / 1 = 한 결과 창으로 합침 (테이블 적을 때만)
DECLARE @DelaySec       INT     = 2;        -- 테이블 사이 대기 초
DECLARE @SampleScanRows INT     = 1000;     -- 샘플값을 뽑을 때 읽는 앞쪽 행수
DECLARE @MaxLen         INT     = 100;      -- 최소/최대/샘플값 표시 최대 글자수

-- ===== 세션 옵션 (권한 불필요, 이 접속에만 적용) =====
SET TRANSACTION ISOLATION LEVEL READ COMMITTED;    -- 기본은 커밋된 데이터만 (Azure SQL DB는 기본이 RCSI라 쓰기를 막지 않음)
                                                   -- 100만 건 이상 샘플 테이블만 WITH (NOLOCK)으로 잠금 없이 읽음
SET LOCK_TIMEOUT 5000;                             -- 잠금을 5초 넘게 기다리면 그 테이블은 건너뜀
SET DEADLOCK_PRIORITY LOW;                         -- 교착이 생기면 이 세션이 먼저 양보

-- ===== 버전 확인: Azure SQL 또는 SQL Server 2019 이상 =====
IF CAST(SERVERPROPERTY('EngineEdition') AS INT) NOT IN (5, 8)
   AND CAST(PARSENAME(CAST(SERVERPROPERTY('ProductVersion') AS NVARCHAR(128)), 4) AS INT) < 15
BEGIN
    RAISERROR(N'Azure SQL Database / Managed Instance 또는 SQL Server 2019 이상에서만 동작합니다.', 16, 1);
    RETURN;
END;

-- ===== 대상 테이블 확인 (메타데이터만 읽음) =====
DECLARE @tcnt INT, @trows BIGINT, @msg NVARCHAR(2000);
SELECT @tcnt = COUNT(*), @trows = SUM(r.row_count)
FROM sys.tables  AS t
JOIN sys.schemas AS s ON s.schema_id = t.schema_id
CROSS APPLY (SELECT SUM(p.rows) AS row_count FROM sys.partitions AS p
              WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS r
WHERE t.is_ms_shipped = 0 AND t.is_external = 0
  AND (s.name = @Schema OR (CHARINDEX(N'%', @Schema) > 0 AND s.name LIKE @Schema))
  AND (t.name = @Table  OR (CHARINDEX(N'%', @Table)  > 0 AND t.name LIKE @Table))
  AND (@ExcludeFilter IS NULL OR t.name NOT LIKE @ExcludeFilter);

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
           (SELECT COUNT(*) FROM sys.columns AS c WHERE c.object_id = t.object_id) AS [컬럼수],
           CASE WHEN @UseSampling = 1 AND r.row_count >= @SampleOverRows
                THEN N'샘플(약 ' + CAST(@SampleRows AS NVARCHAR(20)) + N'행) / 근사'
                ELSE N'전수 / 정확' END AS [조회방식]
    FROM sys.tables  AS t
    JOIN sys.schemas AS s ON s.schema_id = t.schema_id
    CROSS APPLY (SELECT SUM(p.rows) AS row_count FROM sys.partitions AS p
                  WHERE p.object_id = t.object_id AND p.index_id IN (0, 1)) AS r
    WHERE t.is_ms_shipped = 0 AND t.is_external = 0
      AND (s.name = @Schema OR (CHARINDEX(N'%', @Schema) > 0 AND s.name LIKE @Schema))
      AND (t.name = @Table  OR (CHARINDEX(N'%', @Table)  > 0 AND t.name LIKE @Table))
      AND (@ExcludeFilter IS NULL OR t.name NOT LIKE @ExcludeFilter)
    ORDER BY s.name, t.name;

    RAISERROR(N'미리보기만 했습니다. 실제로 실행하려면 @DryRun = 0 으로 바꾸세요.', 0, 1) WITH NOWAIT;
    RETURN;
END;

-- ===== 동적 SQL 템플릿 =====
--   컬럼 분류 cat: S 문자 / D 날짜 / N 숫자·bit·GUID / X 통계 제외 타입 / C 비영속 계산 컬럼
DECLARE
    @tplBlank NVARCHAR(MAX) =
        N'CASE WHEN REPLACE(REPLACE(REPLACE(REPLACE(REPLACE({x}, CHAR(9), N''''), CHAR(10), N''''), CHAR(13), N''''), NCHAR(160), N''''), NCHAR(12288), N'''') = N'''' THEN NULL ELSE {x} END',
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
    @tplSmp NVARCHAR(MAX) =
        N'SELECT {i} AS ord, (SELECT STRING_AGG(LEFT(CONVERT(NVARCHAR(MAX), y.v{fmt}), @len), N'' | '') '
      + N'FROM (SELECT DISTINCT TOP (10) x.v FROM (SELECT TOP (@smpRows) {v} AS v FROM {obj}{hint}) AS x '
      + N'WHERE x.v IS NOT NULL) AS y) AS smp',
    @tplTable NVARCHAR(MAX) = N'SELECT N''{s}'' AS [스키마], N''{t}'' AS [테이블명],
       u.ord AS [컬럼순서], u.col AS [컬럼명], u.typ AS [타입],
       CAST({rows} AS BIGINT) AS [전체행수], g.cnt AS [조회행수], u.nulls AS [NULL건수],
       CAST(100.0 * u.nulls / NULLIF(g.cnt, 0) AS DECIMAL(5, 2)) AS [NULL비율(%)],
       u.mn AS [최소값], u.mx AS [최대값], u.ln AS [최소길이], u.lx AS [최대길이],
       u.dc AS [유니크값수], sm.smp AS [샘플값],
       N''{method}'' AS [조회방식], CAST(u.note AS NVARCHAR(200)) AS [비고]
FROM (SELECT COUNT_BIG(*) AS cnt, {agg}
      FROM {obj} AS src {tablesample}
      CROSS APPLY (SELECT {apply}) AS a) AS g
CROSS APPLY (VALUES {values}) AS u (ord, col, typ, nulls, mn, mx, ln, lx, dc, note)
LEFT JOIN ({unions}) AS sm ON sm.ord = u.ord';

DECLARE @s SYSNAME = N'', @t SYSNAME = N'', @ns SYSNAME, @nt SYSNAME, @oid INT, @rows BIGINT, @k INT = 0, @errs INT = 0,
        @obj NVARCHAR(600), @ts NVARCHAR(100), @method NVARCHAR(100),
        @apply NVARCHAR(MAX), @agg NVARCHAR(MAX), @values NVARCHAR(MAX), @unions NVARCHAR(MAX),
        @one NVARCHAR(MAX), @all NVARCHAR(MAX), @sql NVARCHAR(MAX), @failed NVARCHAR(MAX),
        @delay CHAR(8), @start DATETIME2 = SYSDATETIME(),
        @dfn NVARCHAR(50), @LobFull BIT, @hint NVARCHAR(30);

SET @delay = CONVERT(CHAR(8), DATEADD(SECOND, ISNULL(@DelaySec, 0), 0), 108);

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
      AND (s.name = @Schema OR (CHARINDEX(N'%', @Schema) > 0 AND s.name LIKE @Schema))
      AND (t.name = @Table  OR (CHARINDEX(N'%', @Table)  > 0 AND t.name LIKE @Table))
      AND (@ExcludeFilter IS NULL OR t.name NOT LIKE @ExcludeFilter)
      AND (s.name > @s OR (s.name = @s AND t.name > @t))
    ORDER BY s.name, t.name;

    IF @oid IS NULL BREAK;
    SELECT @s = @ns, @t = @nt, @k += 1;
    SET @obj = QUOTENAME(@s) + N'.' + QUOTENAME(@t);

    IF @UseSampling = 1 AND @rows >= @SampleOverRows
    BEGIN
        -- 큰 테이블: 일부만 읽고 근사치 (저부하)
        SELECT @ts      = N'TABLESAMPLE SYSTEM (' + CAST(@SampleRows AS NVARCHAR(20)) + N' ROWS) WITH (NOLOCK)',
               @hint    = N' WITH (NOLOCK)',            -- 잠금 없이 읽기
               @method  = N'샘플(약 ' + CAST(@SampleRows AS NVARCHAR(20)) + N'행) / 근사',
               @dfn     = N'APPROX_COUNT_DISTINCT(',   -- 유니크 근사 (오차 약 2%)
               @LobFull = 0;                           -- 긴 텍스트는 앞 4000자만
    END
    ELSE
    BEGIN
        -- 작은 테이블: 전체를 읽고 정확하게 (커밋된 데이터만)
        SELECT @ts      = N'',
               @hint    = N'',
               @method  = N'전수 / 정확',
               @dfn     = N'COUNT_BIG(DISTINCT ',      -- 유니크 정확
               @LobFull = 1;                           -- 긴 텍스트도 전체 길이
    END;

    -- 컬럼별 식 만들기 (메타데이터만 읽음)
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
        @unions = STRING_AGG(CASE WHEN d.cat NOT IN ('C', 'X')
                      THEN CAST(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(@tplSmp,
                          N'{i}', d.si),
                          N'{fmt}', d.fmt),
                          N'{hint}', @hint),
                          N'{obj}', @obj),
                          N'{v}', d.vexpr) AS NVARCHAR(MAX)) END, N' UNION ALL ')
                      WITHIN GROUP (ORDER BY d.i)
    FROM (
        SELECT ROW_NUMBER() OVER (ORDER BY c.column_id) AS i,
               CAST(ROW_NUMBER() OVER (ORDER BY c.column_id) AS NVARCHAR(10)) AS si,
               c.name  AS col,
               ty.name AS typ,
               k.cat,
               CASE k.cat WHEN 'S' THEN REPLACE(@tplBlank, N'{x}', x.expr)
                          WHEN 'C' THEN NULL
                          ELSE x.expr END AS vexpr,
               CASE WHEN k.cat = 'D' THEN N', 121'                                -- 날짜: yyyy-mm-dd hh:mi:ss.fff
                    WHEN b.base IN ('float', 'real') THEN N', 3'                   -- 실수: 17자리 그대로 (반올림 없음)
                    WHEN b.base IN ('money', 'smallmoney') THEN N', 2'             -- 금액: 소수 4자리 그대로
                    ELSE N'' END AS fmt,
               -- 길이: 문자형은 글자 수, 정수·소수형은 문자로 바꾼 자릿수, 그 밖의 타입은 NULL
               CASE WHEN k.cat = 'S' THEN N'LEN(a.v{i})'
                    WHEN b.base IN ('tinyint', 'smallint', 'int', 'bigint', 'decimal', 'numeric')
                         THEN N'LEN(CONVERT(NVARCHAR(50), a.v{i}))'
                    END AS lexpr,
               CASE WHEN k.cat = 'C' THEN N'N''비영속 계산 컬럼: 부하 방지로 제외'''
                    WHEN k.cat = 'X' THEN N'N''통계 제외 타입: 행수·NULL만'''
                    WHEN k.cat = 'S' AND (c.max_length = -1 OR b.base IN ('text', 'ntext')) AND @LobFull = 0
                                     THEN N'N''앞 4000자 기준'''
                    ELSE N'NULL' END AS note
        FROM sys.columns AS c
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
                WHEN k.cat = 'S' AND (c.max_length = -1 OR b.base IN ('text', 'ntext')) AND @LobFull = 1
                     THEN N'CAST(' + QUOTENAME(c.name) + N' AS NVARCHAR(MAX))'
                WHEN k.cat = 'S' AND (c.max_length = -1 OR b.base IN ('text', 'ntext'))
                     THEN N'CAST(SUBSTRING(' + QUOTENAME(c.name) + N', 1, 4000) AS NVARCHAR(4000))'
                WHEN b.base = 'bit'
                     THEN N'CAST(' + QUOTENAME(c.name) + N' AS TINYINT)'
                ELSE QUOTENAME(c.name) END AS expr) AS x
        WHERE c.object_id = @oid
    ) AS d;

    SET @one = REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(REPLACE(@tplTable,
                   N'{method}', @method),
                   N'{rows}', CASE WHEN @ts = N'' THEN N'g.cnt'      -- 전수 조회면 실제로 센 행수
                                   ELSE ISNULL(CAST(@rows AS NVARCHAR(20)), N'NULL') END),
                   N'{tablesample}', @ts),
                   N'{agg}', @agg),
                   N'{s}', REPLACE(@s, N'''', N'''''')),
                   N'{t}', REPLACE(@t, N'''', N'''''')),
                   N'{obj}', @obj),
                   N'{apply}', ISNULL(@apply, N'1 AS v0')),
                   N'{values}', @values);
    SET @one = REPLACE(@one, N'{unions}',
                   ISNULL(@unions, N'SELECT 0 AS ord, CAST(NULL AS NVARCHAR(MAX)) AS smp'));

    IF @OneResult = 1
    BEGIN
        -- 한 결과로 합칠 때는 끝에서 한 번에 실행
        SET @all = ISNULL(@all + NCHAR(13) + NCHAR(10) + N'UNION ALL' + NCHAR(13) + NCHAR(10), N'') + @one;
        SET @msg = CONCAT(N'[', @k, N'/', @tcnt, N'] ', @obj, N'  rows=', @rows, N'  ', @method, N'  (쿼리 준비)');
        RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
    END
    ELSE
    BEGIN
        SET @msg = CONCAT(N'[', @k, N'/', @tcnt, N'] ', @obj, N'  rows=', @rows, N'  ', @method);
        RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;

        SET @sql = @one + N'
ORDER BY [컬럼순서]
OPTION (MAXDOP 1, MAX_GRANT_PERCENT = 5);';
        BEGIN TRY
            EXEC sp_executesql @sql, N'@len INT, @smpRows INT', @MaxLen, @SampleScanRows;
        END TRY
        BEGIN CATCH
            SET @errs += 1;
            SET @failed = CONCAT(@failed + N', ', @obj);
            SET @msg = CONCAT(N'    -> 오류, 건너뜀: ', ERROR_MESSAGE());
            RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
        END CATCH;

        IF @k < @tcnt AND ISNULL(@DelaySec, 0) > 0 WAITFOR DELAY @delay;
    END;
END;

IF @OneResult = 1 AND @all IS NOT NULL
BEGIN
    SET @sql = @all + N'
ORDER BY [스키마], [테이블명], [컬럼순서]
OPTION (MAXDOP 1, MAX_GRANT_PERCENT = 5);';
    RAISERROR(N'한 결과로 실행 중...', 0, 1) WITH NOWAIT;
    BEGIN TRY
        EXEC sp_executesql @sql, N'@len INT, @smpRows INT', @MaxLen, @SampleScanRows;
    END TRY
    BEGIN CATCH
        SET @errs += 1;
        SET @msg = CONCAT(N'오류로 전체 실패: ', ERROR_MESSAGE(), N'  -> @OneResult = 0 으로 테이블별 실행하세요.');
        RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;
    END CATCH;
END;

SET @msg = CONCAT(N'완료: ', @k, N'개 테이블, 오류 ', @errs, N'건, ', DATEDIFF(SECOND, @start, SYSDATETIME()), N'초',
                  CASE WHEN @failed IS NOT NULL THEN N'  / 실패: ' + @failed END);
RAISERROR(N'%s', 0, 1, @msg) WITH NOWAIT;

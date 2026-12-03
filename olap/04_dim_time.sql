-- =============================================================================
-- 04_dim_time.sql
-- Отдельный скрипт формирования ресурса (метрики) «Время».
--
-- Таблица dim_time содержит:
--   | Код | Дата начала месяца | Дата окончания месяца | Название месяца |
--     Год | Номер квартала | Название квартала |
--
-- Код месяца = YYYYMM (например, 202601). На этот код ссылаются
-- fact_purchases / fact_sales / fact_personnel / fact_stock (time_code).
--
-- Скрипт идемпотентный: повторный запуск обновляет существующие строки
-- и добавляет недостающие месяцы. Запускать после 01_ddl_olap.sql
-- и до 03_load_data.sql.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 1. Название квартала по номеру
-- -----------------------------------------------------------------------------
create or replace function fn_quarter_name(p_quarter smallint)
returns text
language sql
immutable
as $$
    select (array['I квартал', 'II квартал', 'III квартал', 'IV квартал'])[p_quarter];
$$;

-- -----------------------------------------------------------------------------
-- 2. Процедура генерации календаря месяцев
--    p_year_from / p_year_to — диапазон лет (по умолчанию 2020..2030).
-- -----------------------------------------------------------------------------
create or replace procedure load_dim_time(
    p_year_from integer default 2020,
    p_year_to   integer default 2030
)
language plpgsql
as $$
begin
    if p_year_from > p_year_to then
        raise exception 'p_year_from (%) больше p_year_to (%)', p_year_from, p_year_to;
    end if;

    insert into dim_time
    (
        code,
        date_begin,
        date_end,
        month_name,
        year,
        quarter_no,
        quarter_name
    )
    select
        (y * 100 + m)::integer                                            as code,
        make_date(y, m, 1)                                                as date_begin,
        (make_date(y, m, 1) + interval '1 month - 1 day')::date           as date_end,
        (array['Январь', 'Февраль', 'Март', 'Апрель', 'Май', 'Июнь',
               'Июль', 'Август', 'Сентябрь', 'Октябрь', 'Ноябрь', 'Декабрь'])[m] as month_name,
        y                                                                 as year,
        (((m - 1) / 3) + 1)::smallint                                     as quarter_no,
        fn_quarter_name((((m - 1) / 3) + 1)::smallint)                    as quarter_name
    from generate_series(p_year_from, p_year_to) as y
    cross join generate_series(1, 12) as m
    on conflict (code) do update
        set date_begin   = excluded.date_begin,
            date_end     = excluded.date_end,
            month_name   = excluded.month_name,
            year         = excluded.year,
            quarter_no   = excluded.quarter_no,
            quarter_name = excluded.quarter_name;

    raise notice 'dim_time: сформировано месяцев за %-%', p_year_from, p_year_to;
end;
$$;

-- -----------------------------------------------------------------------------
-- 3. Запуск: календарь на 2020..2030 годы (132 месяца)
-- -----------------------------------------------------------------------------
call load_dim_time(2020, 2030);

-- -----------------------------------------------------------------------------
-- 4. Контроль результата
-- -----------------------------------------------------------------------------
-- Количество месяцев должно быть равно (2030 - 2020 + 1) * 12 = 132
select count(*) as months_total from dim_time;

-- Пример выборки: 1 квартал 2026 года
select code,
       date_begin,
       date_end,
       month_name,
       year,
       quarter_no,
       quarter_name
from dim_time
where year = 2026
  and quarter_no = 1
order by code;

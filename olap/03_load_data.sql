-- =============================================================================
-- 03_load_data.sql
-- PL/pgSQL-скрипт загрузки ресурсов из staging (stg.*) в OLAP-модель.
--
-- Схема потока:
--   MSSQL (02_extract_mssql.sql)
--        -> stg.dim_* / stg.fact_*
--        -> dim_* / fact_*   (этот скрипт)
--
-- Все процедуры идемпотентны: повторная загрузка того же периода обновляет
-- строки (upsert), а не дублирует их.
--
-- Запуск целиком:
--   psql -d db2026 -f 03_load_data.sql
-- Выборочно:
--   call load_all('2026-01-01', '2027-01-01');
-- =============================================================================

-- =============================================================================
-- 1. Справочники
-- =============================================================================

-- 1.1. Единицы измерения
create or replace procedure load_dim_ranges()
language plpgsql
as $$
begin
    insert into dim_ranges (external_id, name, factor)
    select distinct on (s.external_id)
           s.external_id,
           s.name,
           s.factor
    from stg.dim_ranges s
    where s.external_id is not null
    order by s.external_id
    on conflict (external_id) do update
        set name     = excluded.name,
            factor   = excluded.factor,
            date_upd = now();

    raise notice 'dim_ranges: % строк', (select count(*) from dim_ranges);
end;
$$;

-- 1.2. Поставщики
create or replace procedure load_dim_vendors()
language plpgsql
as $$
begin
    insert into dim_vendors (external_id, name, group_external_id, group_name)
    select distinct on (s.external_id)
           s.external_id,
           s.name,
           s.group_external_id,
           s.group_name
    from stg.dim_vendors s
    where s.external_id is not null
    order by s.external_id
    on conflict (external_id) do update
        set name              = excluded.name,
            group_external_id = excluded.group_external_id,
            group_name        = excluded.group_name,
            date_upd          = now();

    raise notice 'dim_vendors: % строк', (select count(*) from dim_vendors);
end;
$$;

-- 1.3. Категории (двухфазно: сначала все узлы, затем родители,
--      потому что иерархия в источнике может быть любой глубины)
create or replace procedure load_dim_categs()
language plpgsql
as $$
begin
    -- фаза 1: создать/обновить все категории без родителя
    insert into dim_categs (external_id, name)
    select distinct on (s.external_id)
           s.external_id,
           s.name
    from stg.dim_categs s
    where s.external_id is not null
    order by s.external_id
    on conflict (external_id) do update
        set name     = excluded.name,
            date_upd = now();

    -- фаза 2: проставить parent_id, пока есть изменения
    --         (цикл завершается, когда ни одна строка не обновилась)
    loop
        update dim_categs c
           set parent_id = p.id,
               date_upd  = now()
          from dim_categs p
          join stg.dim_categs s on s.parent_external_id = p.external_id
         where s.external_id = c.external_id
           and c.parent_id is distinct from p.id;

        exit when not found;
    end loop;

    raise notice 'dim_categs: % строк', (select count(*) from dim_categs);
end;
$$;

-- 1.4. Товары
create or replace procedure load_dim_products()
language plpgsql
as $$
begin
    insert into dim_products (external_id, name, categ_id, range_id, vendor_id, is_active)
    select distinct on (s.external_id)
           s.external_id,
           s.name,
           c.id,
           r.id,
           v.id,
           coalesce(s.is_active, true)
    from stg.dim_products s
    left join dim_categs  c on c.external_id = s.categ_external_id
    left join dim_ranges  r on r.external_id = s.range_external_id
    left join dim_vendors v on v.external_id = s.vendor_external_id
    where s.external_id is not null
    order by s.external_id
    on conflict (external_id) do update
        set name      = excluded.name,
            categ_id  = excluded.categ_id,
            range_id  = excluded.range_id,
            vendor_id = excluded.vendor_id,
            is_active = excluded.is_active,
            date_upd  = now();

    raise notice 'dim_products: % строк', (select count(*) from dim_products);
end;
$$;

-- 1.5. Сотрудники
create or replace procedure load_dim_employees()
language plpgsql
as $$
begin
    insert into dim_employees (external_id, full_name, position, department, hire_date)
    select distinct on (s.external_id)
           s.external_id,
           s.full_name,
           s.position,
           s.department,
           s.hire_date
    from stg.dim_employees s
    where s.external_id is not null
    order by s.external_id
    on conflict (external_id) do update
        set full_name  = excluded.full_name,
            position   = excluded.position,
            department = excluded.department,
            hire_date  = excluded.hire_date,
            date_upd   = now();

    raise notice 'dim_employees: % строк', (select count(*) from dim_employees);
end;
$$;

-- =============================================================================
-- 2. Факты по направлениям анализа
-- =============================================================================

-- 2.1. Анализ закупки продукции
create or replace procedure load_fact_purchases(
    p_from date default '1900-01-01',
    p_to   date default '2100-01-01'
)
language plpgsql
as $$
declare
    v_count bigint;
begin
    insert into fact_purchases
    (
        source_id, product_id, range_id, categ_id, vendor_id,
        quantity, amount, price, time_code
    )
    select distinct on (s.source_id)
           s.source_id,
           p.id,
           r.id,
           c.id,
           v.id,
           coalesce(s.quantity, 0),
           coalesce(s.amount, 0),
           coalesce(s.price, 0),
           fn_time_code(s.period_date)
    from stg.fact_purchases s
    join dim_products p on p.external_id = s.product_external_id
    join dim_ranges   r on r.external_id = s.range_external_id
    join dim_categs   c on c.external_id = s.categ_external_id
    join dim_vendors  v on v.external_id = s.vendor_external_id
    join dim_time     t on t.code = fn_time_code(s.period_date)
    where s.period_date >= p_from
      and s.period_date <  p_to
      and s.source_id is not null
    order by s.source_id
    on conflict (source_id) do update
        set product_id = excluded.product_id,
            range_id   = excluded.range_id,
            categ_id   = excluded.categ_id,
            vendor_id  = excluded.vendor_id,
            quantity   = excluded.quantity,
            amount     = excluded.amount,
            price      = excluded.price,
            time_code  = excluded.time_code;

    get diagnostics v_count = row_count;
    raise notice 'fact_purchases: обработано % строк', v_count;
end;
$$;

-- 2.2. Анализ продажи товара
create or replace procedure load_fact_sales(
    p_from date default '1900-01-01',
    p_to   date default '2100-01-01'
)
language plpgsql
as $$
declare
    v_count bigint;
begin
    insert into fact_sales
    (
        source_id, product_id, vendor_id,
        quantity, amount, discount_amount, cost_amount, time_code
    )
    select distinct on (s.source_id)
           s.source_id,
           p.id,
           v.id,
           coalesce(s.quantity, 0),
           coalesce(s.amount, 0),
           coalesce(s.discount_amount, 0),
           coalesce(s.cost_amount, 0),
           fn_time_code(s.period_date)
    from stg.fact_sales s
    join dim_products p on p.external_id = s.product_external_id
    left join dim_vendors v on v.external_id = s.vendor_external_id
    join dim_time t on t.code = fn_time_code(s.period_date)
    where s.period_date >= p_from
      and s.period_date <  p_to
      and s.source_id is not null
    order by s.source_id
    on conflict (source_id) do update
        set product_id      = excluded.product_id,
            vendor_id       = excluded.vendor_id,
            quantity        = excluded.quantity,
            amount          = excluded.amount,
            discount_amount = excluded.discount_amount,
            cost_amount     = excluded.cost_amount,
            time_code       = excluded.time_code;

    get diagnostics v_count = row_count;
    raise notice 'fact_sales: обработано % строк', v_count;
end;
$$;

-- 2.3. Анализ работы персонала
create or replace procedure load_fact_personnel(
    p_from date default '1900-01-01',
    p_to   date default '2100-01-01'
)
language plpgsql
as $$
declare
    v_count bigint;
begin
    insert into fact_personnel
    (
        source_id, employee_id, orders_count, revenue, hours_worked, time_code
    )
    select distinct on (s.source_id)
           s.source_id,
           e.id,
           coalesce(s.orders_count, 0),
           coalesce(s.revenue, 0),
           coalesce(s.hours_worked, 0),
           fn_time_code(s.period_date)
    from stg.fact_personnel s
    join dim_employees e on e.external_id = s.employee_external_id
    join dim_time t on t.code = fn_time_code(s.period_date)
    where s.period_date >= p_from
      and s.period_date <  p_to
      and s.source_id is not null
    order by s.source_id
    on conflict (source_id) do update
        set employee_id  = excluded.employee_id,
            orders_count = excluded.orders_count,
            revenue      = excluded.revenue,
            hours_worked = excluded.hours_worked,
            time_code    = excluded.time_code;

    get diagnostics v_count = row_count;
    raise notice 'fact_personnel: обработано % строк', v_count;
end;
$$;

-- 2.4. Анализ остатков
create or replace procedure load_fact_stock(
    p_from date default '1900-01-01',
    p_to   date default '2100-01-01'
)
language plpgsql
as $$
declare
    v_count bigint;
begin
    insert into fact_stock
    (
        source_id, product_id,
        qty_begin, qty_in, qty_out, qty_end, amount_end, time_code
    )
    select distinct on (s.source_id)
           s.source_id,
           p.id,
           coalesce(s.qty_begin, 0),
           coalesce(s.qty_in, 0),
           coalesce(s.qty_out, 0),
           coalesce(s.qty_end, 0),
           coalesce(s.amount_end, 0),
           fn_time_code(s.period_date)
    from stg.fact_stock s
    join dim_products p on p.external_id = s.product_external_id
    join dim_time t on t.code = fn_time_code(s.period_date)
    where s.period_date >= p_from
      and s.period_date <  p_to
      and s.source_id is not null
    order by s.source_id
    on conflict (source_id) do update
        set product_id = excluded.product_id,
            qty_begin  = excluded.qty_begin,
            qty_in     = excluded.qty_in,
            qty_out    = excluded.qty_out,
            qty_end    = excluded.qty_end,
            amount_end = excluded.amount_end,
            time_code  = excluded.time_code;

    get diagnostics v_count = row_count;
    raise notice 'fact_stock: обработано % строк', v_count;
end;
$$;

-- =============================================================================
-- 3. Мастер-процедура: полная загрузка за период
-- =============================================================================
create or replace procedure load_all(
    p_from date,
    p_to   date
)
language plpgsql
as $$
declare
    v_year_from integer := extract(year from p_from)::int;
    v_year_to   integer := extract(year from p_to - 1)::int;
begin
    raise notice '=== Загрузка OLAP за % .. % ===', p_from, p_to;

    -- 0. календарь (на всякий случай расширяем диапазон)
    call load_dim_time(v_year_from, v_year_to);

    -- 1. справочники (порядок важен из-за внешних ключей)
    call load_dim_ranges();
    call load_dim_vendors();
    call load_dim_categs();
    call load_dim_products();
    call load_dim_employees();

    -- 2. факты
    call load_fact_purchases(p_from, p_to);
    call load_fact_sales(p_from, p_to);
    call load_fact_personnel(p_from, p_to);
    call load_fact_stock(p_from, p_to);

    raise notice '=== Загрузка завершена ===';
end;
$$;

-- =============================================================================
-- 4. Контроль качества данных
-- =============================================================================
create or replace view v_olap_quality as
select 'fact_purchases' as table_name, count(*) as rows_total,
       count(*) filter (where time_code is null) as rows_without_time_code
from fact_purchases
union all
select 'fact_sales', count(*),
       count(*) filter (where time_code is null)
from fact_sales
union all
select 'fact_personnel', count(*),
       count(*) filter (where time_code is null)
from fact_personnel
union all
select 'fact_stock', count(*),
       count(*) filter (where time_code is null)
from fact_stock;

-- Строки фактов, для которых не нашлось измерения (должно быть 0):
-- select count(*) from stg.fact_purchases s
--  left join dim_products p on p.external_id = s.product_external_id
--  where p.id is null;

-- =============================================================================
-- 5. Пример запуска
-- =============================================================================
-- call load_all('2026-01-01', '2027-01-01');
-- select * from v_olap_quality;

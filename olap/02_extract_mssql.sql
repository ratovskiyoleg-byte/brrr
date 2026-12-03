-- =============================================================================
-- 02_extract_mssql.sql
-- SQL-запросы выборки ресурсов из источника MSSQL (SQL Server 2016+).
--
-- Результат каждого запроса — плоский набор строк, который загружается
-- в соответствующую stg-таблицу PostgreSQL (см. 01_ddl_olap.sql, раздел 3).
--
-- Соответствие «запрос -> stg-таблица -> факт»:
--   1.1 dim_ranges            -> stg.dim_ranges        -> dim_ranges
--   1.2 dim_categs            -> stg.dim_categs        -> dim_categs
--   1.3 dim_vendors           -> stg.dim_vendors       -> dim_vendors
--   1.4 dim_products          -> stg.dim_products      -> dim_products
--   1.5 dim_employees         -> stg.dim_employees     -> dim_employees
--   2.1 purchases             -> stg.fact_purchases    -> fact_purchases
--   2.2 sales                 -> stg.fact_sales        -> fact_sales
--   2.3 personnel             -> stg.fact_personnel    -> fact_personnel
--   2.4 stock                 -> stg.fact_stock        -> fact_stock
--
-- ВАЖНО: имена таблиц/полей ниже — контракт источника. Если в вашей базе
-- они отличаются, поправьте ТОЛЬКО секцию FROM/JOIN и имена колонок,
-- сохранив выходные алиасы (source_id, product_external_id, ...): по ним
-- работает загрузка в PostgreSQL.
--
-- Файл сохранён в UTF-8. При проблемах с кириллицей в старом SSMS
-- откройте его через «File -> Open -> File» с выбором кодировки UTF-8.
-- =============================================================================

use [<ИмяБазыИсточника>];
go

-- Период выгрузки. Для инкрементальной загрузки подставляйте границы месяца.
declare @date_from date = '2026-01-01';
declare @date_to   date = '2027-01-01';   -- правая граница не включается

-- =============================================================================
-- 0. Диагностика: какие таблицы/колонки реально есть в источнике
-- =============================================================================
-- select t.name as table_name, c.name as column_name, ty.name as data_type
-- from sys.tables t
-- join sys.columns c on c.object_id = t.object_id
-- join sys.types ty on ty.user_type_id = c.user_type_id
-- order by t.name, c.column_id;

-- =============================================================================
-- 1. Справочники (измерения)
-- =============================================================================

-- 1.1. Единицы измерения
select
    s.id            as external_id,
    s.sizeid        as name,
    s.portionrate   as factor
from [size] s;

-- 1.2. Категории товаров (иерархия)
select
    c.id            as external_id,
    c.[description] as name,
    nullif(c.parentid, 0) as parent_external_id
from [category] c;

-- 1.3. Поставщики + группа поставщиков
select
    v.id                 as external_id,
    v.clientid           as name,
    v.clientgroup        as group_external_id,
    vg.[description]     as group_name
from [vendors] v
left join [vendorgroup] vg on vg.vendorgroupid = v.clientgroup;

-- 1.4. Товары
select
    p.id            as external_id,
    p.[name]        as name,
    p.categoryid    as categ_external_id,
    p.sizeid        as range_external_id,
    p.vendorid      as vendor_external_id,
    case when p.isactive = 1 then 1 else 0 end as is_active
from [product] p;

-- 1.5. Сотрудники
select
    e.id            as external_id,
    e.fullname      as full_name,
    e.[position]    as [position],
    e.department    as department,
    e.hiredate      as hire_date
from [employee] e;

-- =============================================================================
-- 2. Факты по направлениям анализа
-- =============================================================================

-- -----------------------------------------------------------------------------
-- 2.1. Анализ закупки продукции
--      Метрики: количество, сумма, цена.
--      Разрез: товар, категория, поставщик, единица измерения, месяц.
-- -----------------------------------------------------------------------------
select
    pi.id                           as source_id,
    pi.productid                    as product_external_id,
    p.categoryid                    as categ_external_id,
    ph.vendorid                     as vendor_external_id,
    p.sizeid                        as range_external_id,
    cast(pi.quantity as decimal(18,3)) as quantity,
    cast(pi.amount   as decimal(18,2)) as amount,
    cast(pi.amount / nullif(pi.quantity, 0) as decimal(18,2)) as price,
    cast(ph.documentdate as date)   as period_date
from [purchase_item] pi
join [purchase] ph on ph.id = pi.purchaseid
join [product]  p  on p.id  = pi.productid
where ph.documentdate >= @date_from
  and ph.documentdate <  @date_to;

-- -----------------------------------------------------------------------------
-- 2.2. Анализ продажи товара
--      Метрики: количество, сумма продажи, скидка, себестоимость.
--      Разрез: товар, поставщик, месяц.
-- -----------------------------------------------------------------------------
select
    si.id                              as source_id,
    si.productid                       as product_external_id,
    p.vendorid                         as vendor_external_id,
    cast(si.quantity as decimal(18,3)) as quantity,
    cast(si.amount   as decimal(18,2)) as amount,
    cast(isnull(si.discount, 0) as decimal(18,2)) as discount_amount,
    cast(isnull(si.cost, 0)     as decimal(18,2)) as cost_amount,
    cast(sh.documentdate as date)      as period_date
from [sale_item] si
join [sale] sh   on sh.id = si.saleid
join [product] p on p.id  = si.productid
where sh.documentdate >= @date_from
  and sh.documentdate <  @date_to;

-- -----------------------------------------------------------------------------
-- 2.3. Анализ работы персонала
--      Метрики: число заказов, выручка, отработанные часы (агрегат за месяц).
--      Разрез: сотрудник, месяц.
--      Продажи и табель часов агрегируются отдельно, чтобы не было
--      размножения строк (fan-out) при join.
--      source_id детерминированный: employee_id * 10000 + YYYYMM.
-- -----------------------------------------------------------------------------
with sales as
(
    select
        sh.employeeid,
        datefromparts(year(sh.documentdate), month(sh.documentdate), 1) as month_start,
        count(distinct sh.id)             as orders_count,
        cast(sum(si.amount) as decimal(18,2)) as revenue
    from [sale] sh
    join [sale_item] si on si.saleid = sh.id
    where sh.documentdate >= @date_from
      and sh.documentdate <  @date_to
      and sh.employeeid is not null
    group by sh.employeeid,
             datefromparts(year(sh.documentdate), month(sh.documentdate), 1)
),
hours as
(
    select
        t.employeeid,
        datefromparts(year(t.workdate), month(t.workdate), 1) as month_start,
        cast(sum(t.hours) as decimal(18,2)) as hours_worked
    from [timesheet] t
    where t.workdate >= @date_from
      and t.workdate <  @date_to
    group by t.employeeid,
             datefromparts(year(t.workdate), month(t.workdate), 1)
),
months as
(
    select employeeid, month_start from sales
    union
    select employeeid, month_start from hours
)
select
    cast(m.employeeid as bigint) * 10000
        + year(m.month_start) * 100
        + month(m.month_start)         as source_id,
    m.employeeid                       as employee_external_id,
    coalesce(s.orders_count, 0)        as orders_count,
    coalesce(s.revenue, 0)             as revenue,
    coalesce(h.hours_worked, 0)        as hours_worked,
    m.month_start                      as period_date
from months m
join [employee] e on e.id = m.employeeid
left join sales s on s.employeeid = m.employeeid and s.month_start = m.month_start
left join hours h on h.employeeid = m.employeeid and h.month_start = m.month_start;

-- -----------------------------------------------------------------------------
-- 2.4. Анализ остатков (снимок на конец месяца)
--      Метрики: остаток на начало, приход, расход, остаток на конец, сумма остатка.
--      Разрез: товар, месяц.
-- -----------------------------------------------------------------------------
select
    cast(st.productid as bigint) * 10000
        + year(st.period_date) * 100
        + month(st.period_date)        as source_id,
    st.productid                       as product_external_id,
    cast(st.qty_begin  as decimal(18,3)) as qty_begin,
    cast(st.qty_in     as decimal(18,3)) as qty_in,
    cast(st.qty_out    as decimal(18,3)) as qty_out,
    cast(st.qty_begin + st.qty_in - st.qty_out as decimal(18,3)) as qty_end,
    cast(st.amount_end as decimal(18,2)) as amount_end,
    datefromparts(year(st.period_date), month(st.period_date), 1) as period_date
from [stock] st
where st.period_date >= @date_from
  and st.period_date <  @date_to;

-- =============================================================================
-- 3. Примечания по выгрузке
-- =============================================================================
-- * Для регулярной загрузки оберните каждый запрос в хранимую процедуру
--   с параметрами @date_from / @date_to и вызывайте её из ETL-задачи.
-- * Если в источнике есть «мягко удалённые» строки (isdeleted/status),
--   добавьте фильтр в WHERE — иначе в OLAP попадут удалённые документы.
-- * Даты приводите к типу date (не datetime) — это гарантирует, что
--   fn_time_code() в PostgreSQL построит корректный код месяца.

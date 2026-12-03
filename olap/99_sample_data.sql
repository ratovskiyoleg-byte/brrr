-- =============================================================================
-- 99_sample_data.sql
-- Демонстрационные данные для проверки пайплайна без MSSQL.
-- Заполняет stg.* и вызывает load_all(). Запускать после 01/04/03.
-- =============================================================================

truncate stg.dim_ranges, stg.dim_categs, stg.dim_vendors,
         stg.dim_products, stg.dim_employees,
         stg.fact_purchases, stg.fact_sales, stg.fact_personnel, stg.fact_stock;

insert into stg.dim_ranges (external_id, name, factor) values
    (1, 'шт',  1.000),
    (2, 'кг',  1000.000);

insert into stg.dim_categs (external_id, name, parent_external_id) values
    (10, 'Напитки', null),
    (11, 'Соки',    10),
    (12, 'Вода',    10);

insert into stg.dim_vendors (external_id, name, group_external_id, group_name) values
    (100, 'ООО Ромашка', 5, 'Поставщики'),
    (101, 'ИП Петров',   5, 'Поставщики');

insert into stg.dim_products
    (external_id, name, categ_external_id, range_external_id, vendor_external_id, is_active) values
    (1000, 'Сок апельсиновый', 11, 1, 100, true),
    (1001, 'Вода питьевая',    12, 2, 101, true);

insert into stg.dim_employees
    (external_id, full_name, position, department, hire_date) values
    (7, 'Иванов И.И.', 'Менеджер', 'Продажи', '2024-03-01');

-- Закупки: январь и февраль 2026
insert into stg.fact_purchases
    (source_id, product_external_id, categ_external_id, vendor_external_id,
     range_external_id, quantity, amount, price, period_date) values
    (1, 1000, 11, 100, 1, 100, 5000.00, 50.00, '2026-01-15'),
    (2, 1001, 12, 101, 2,  20, 4000.00, 200.00, '2026-02-10');

-- Продажи
insert into stg.fact_sales
    (source_id, product_external_id, vendor_external_id,
     quantity, amount, discount_amount, cost_amount, period_date) values
    (10, 1000, 100, 30, 2400.00, 100.00, 1500.00, '2026-01-20'),
    (11, 1001, 101,  5, 1600.00,   0.00,  1000.00, '2026-02-11');

-- Персонал (агрегат за месяц)
insert into stg.fact_personnel
    (source_id, employee_external_id, orders_count, revenue, hours_worked, period_date) values
    (70001, 7, 12, 4000.00, 160.00, '2026-01-01'),
    (70002, 7,  9, 3000.00, 150.00, '2026-02-01');

-- Остатки на конец месяца
insert into stg.fact_stock
    (source_id, product_external_id, qty_begin, qty_in, qty_out,
     qty_end, amount_end, period_date) values
    (1, 1000, 0, 100, 30, 70, 3500.00, '2026-01-31'),
    (2, 1001, 0,  20,  5, 15, 3000.00, '2026-02-28');

call load_all('2026-01-01', '2027-01-01');

select * from v_olap_quality;

select 'purchases' as direction, t.code, t.month_name, f.quantity, f.amount
from fact_purchases f join dim_time t on t.code = f.time_code
union all
select 'sales', t.code, t.month_name, f.quantity, f.amount
from fact_sales f join dim_time t on t.code = f.time_code
union all
select 'stock', t.code, t.month_name, f.qty_end, f.amount_end
from fact_stock f join dim_time t on t.code = f.time_code
order by 1, 2;

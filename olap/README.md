# OLAP-модель: перенос ресурсов по направлениям

Комплект скриптов для переноса ресурсов из учётной системы MSSQL в OLAP-базу
PostgreSQL `db2026` по четырём направлениям анализа:

1. Анализ закупки продукции
2. Анализ продажи товара
3. Анализ работы персонала
4. Анализ остатков

Дополнительно формируется ресурс (метрика) **Время** — календарь месяцев
с кварталами, на который ссылаются все факты.

## Состав

| Файл | Что делает |
|------|------------|
| `01_ddl_olap.sql` | DDL OLAP-базы PostgreSQL: измерения `dim_*`, факты `fact_*`, staging `stg.*`, индексы и внешние ключи |
| `02_extract_mssql.sql` | SQL-запросы выборки ресурсов из MSSQL (справочники + 4 направления) |
| `03_load_data.sql` | PL/pgSQL-процедуры загрузки `stg.* -> dim_* / fact_*` (upsert) |
| `04_dim_time.sql` | Отдельный скрипт формирования ресурса «Время» (`dim_time`) |

## Порядок запуска

```bash
# 1. Создать базу (вне транзакции)
psql -U postgres -c "create database db2026;"

# 2. Структура
psql -d db2026 -f 01_ddl_olap.sql

# 3. Календарь (ресурс «Время»)
psql -d db2026 -f 04_dim_time.sql

# 4. Загрузка справочников и фактов
psql -d db2026 -f 03_load_data.sql
psql -d db2026 -c "call load_all('2026-01-01', '2027-01-01');"
```

Выгрузка из MSSQL (`02_extract_mssql.sql`) выполняется в источнике, результат
каждого запроса кладётся в одноимённую `stg`-таблицу PostgreSQL (через
SSIS / bcp / Python / любой ETL).

## Модель данных

```
                 dim_time (код YYYYMM)
                        |
 dim_products --- fact_purchases
 dim_vendors  --- fact_sales
 dim_categs   --- fact_stock
 dim_employees --- fact_personnel
 dim_ranges   --- (закупки/товары)
```

### Направления -> ресурсы

| Направление | Факт-таблица | Измерения | Метрики |
|-------------|--------------|-----------|---------|
| Закупка продукции | `fact_purchases` | товар, категория, поставщик, единица измерения, время | количество, сумма, цена |
| Продажа товара | `fact_sales` | товар, поставщик, время | количество, сумма, скидка, себестоимость |
| Работа персонала | `fact_personnel` | сотрудник, время | число заказов, выручка, отработанные часы |
| Остатки | `fact_stock` | товар, время | остаток на начало, приход, расход, остаток на конец, сумма остатка |

### Ресурс «Время» (`dim_time`)

| Поле | Тип | Смысл |
|------|-----|-------|
| `code` | `integer` | Код месяца `YYYYMM` (PK), например `202601` |
| `date_begin` | `date` | Дата начала месяца |
| `date_end` | `date` | Дата окончания месяца |
| `month_name` | `text` | Название месяца («Январь» … «Декабрь») |
| `year` | `smallint` | Год |
| `quarter_no` | `smallint` | Номер квартала (1–4) |
| `quarter_name` | `text` | Название квартала («I квартал» … «IV квартал») |

Процедура `load_dim_time(2020, 2030)` заполняет 132 месяца и идемпотентна:
повторный запуск обновляет существующие строки и добавляет недостающие.

## Контракт источника MSSQL

Запросы `02_extract_mssql.sql` написаны под следующие таблицы:

| Таблица MSSQL | Используется для |
|---------------|------------------|
| `[size]` | `dim_ranges` |
| `[category]` | `dim_categs` (иерархия `parentid`) |
| `[vendors]`, `[vendorgroup]` | `dim_vendors` |
| `[product]` | `dim_products` |
| `[employee]` | `dim_employees` |
| `[purchase]`, `[purchase_item]` | `fact_purchases` |
| `[sale]`, `[sale_item]` | `fact_sales` |
| `[sale]`, `[sale_item]`, `[employee]`, `[timesheet]` | `fact_personnel` |
| `[stock]` | `fact_stock` |

При отличии реальной схемы правятся только секции `FROM/JOIN` и имена колонок —
выходные алиасы (`source_id`, `product_external_id`, …) должны остаться
прежними, по ним работает загрузка.

## Идемпотентность и повторная загрузка

* Справочники: `insert ... on conflict (external_id) do update`.
* Факты: `insert ... on conflict (source_id) do update`, где `source_id` —
  стабильный ключ строки источника.
* Период загрузки задаётся аргументами `load_all(p_from, p_to)`.
* Повторный запуск за тот же период не создаёт дублей.

## Проверки

```sql
-- 132 месяца в календаре
select count(*) from dim_time;

-- объёмы фактов
select * from v_olap_quality;

-- пример аналитики: продажи по месяцам
select t.year, t.quarter_name, t.month_name,
       sum(f.amount) as revenue
from fact_sales f
join dim_time t on t.code = f.time_code
group by t.year, t.quarter_no, t.quarter_name, t.code, t.month_name
order by t.code;
```

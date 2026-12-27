-- выделяем память под тяжелую группировку 2.4 млн строк кликстрима
SET work_mem = '1900MB';
--------------------------------------------------
-- Витрина 1: очищенные продажи, товары и расчет чистой прибыли по позициям
begin;

create materialized view sales as
select oi.order_item_id, 
		oi.order_id, 
		oi.user_id, 
		oi.status, 
		date_trunc('day', oi.created_at)::date as created_date, 
		oi.sale_price, 
		tp.category, 
		tp.brand, 
		tp.cost, 
		tu.country, 
		tu.traffic_source, 
		oi.sale_price - tp.cost as profit
from tl_order_items oi
join tl_products tp on oi.product_id = tp.product_id
join tl_users tu on oi.user_id = tu.user_id;

create unique index indx_sales_id on sales(order_item_id);
create index idx_sales_created_at on sales(created_date);

commit;
----------------------------------------------------
-- Витрина 2: свертка сырых событий в сессии с флагами прохождения этапов воронки
begin;

create materialized view funnel as
select session_id,
		date_trunc('day', min(created_at))::date as session_date, 
		max(user_id) as user_id,
		max(traffic_source) as traffic_source,
		max(case when event_type = 'home' then 1 else 0 end) as has_home,
		max(case when event_type = 'department' then 1 else 0 end) as has_department,
		max(case when event_type = 'product' then 1 else 0 end) as has_product,
		max(case when event_type = 'cart' then 1 else 0 end) as has_cart,
		max(case when event_type = 'purchase' then 1 else 0 end) as has_purchase,
		max(case when event_type = 'cancel' then 1 else 0 end) as has_cancel
from tl_events
group by session_id;

create unique index idx_funnel_session_id on funnel(session_id);
create index idx_funnel_session_date on funnel(session_date);

commit;
-------------------------------------------
-- Витрина 3: профиль клиентов, кол-во выкупленных заказов, даты покупок и LTV
begin;

create materialized view users_cohorts as
with user_sales as(
select user_id,
		count(distinct order_id) as total_orders,
		min(created_date) as first_order_date,
		max(created_date) as last_order_date,
		sum(sale_price) as LTV
from sales 
where status not in('Cancelled', 'Returned')
group by user_id)

select tu.user_id,
		date_trunc('day', tu.created_at)::date as reg_date,
		tu.country, 
		tu.traffic_source,
		tu.gender,
		tu.age,
		coalesce(us.total_orders,0) as total_orders,
		us.first_order_date,
		us.last_order_date,
		coalesce(us.LTV,0) as LTV
from tl_users tu
left join user_sales us on tu.user_id = us.user_id;

create unique index idx_users_cohorts_user_id ON users_cohorts(user_id);
create index idx_users_cohorts_reg_date ON users_cohorts(reg_date);

commit;

-- обычные VIEW-обертки, чтобы Power BI видел материализованные витрины при импорте
create view v_sales as select * from sales;
create view v_funnel as select * from funnel;
create view v_users_cohorts as select * from users_cohorts;

--------------------------------------------------
-- Запрос 1: конверсия воронки по каждому источнику трафика
select traffic_source,
		count(session_id) as cnt_id,
		sum(has_product) as cnt_has_product,
		sum(has_cart) as cnt_has_cart,
		sum(has_purchase) as cnt_has_purchase,
		round(100.0*sum(has_purchase)/count(session_id),2) as cr_pct
from funnel
group by traffic_source;
---------------------------------------------------
-- Запрос 2: ABC-анализ категорий товаров по накопительной доле чистой прибыли
with cat_profit as (
select category, 
		sum(sale_price) as net_revenue,
		sum(profit) as net_profit
from sales
where status not in('Cancelled', 'Returned')
group by category)
select category,
		net_revenue,
		net_profit,
		round(100.0*net_profit/sum(net_profit) over(),2) as profit_share_pct,
		round(100.0*sum(net_profit) over(order by net_profit desc)/sum(net_profit) over(),2) as cum_profit_pct,
		case
			when 100.0*sum(net_profit) over(order by net_profit desc)/sum(net_profit) over() <=80 then 'A'
			when 100.0*sum(net_profit) over(order by net_profit desc)/sum(net_profit) over() <=95 then 'B'
			else 'C' end as abc_profit
from cat_profit
order by net_profit desc;
-----------------------------------------------------
-- Запрос 3: нумерация заказов клиента и расчет среднего интервала между повторными покупками
with user_orders as (
select user_id,
		order_id,
		min(created_date) as order_date
from sales
where status not in ('Cancelled', 'Returned')
group by user_id, order_id
),
numbered_orders as(
select user_id,
		order_id,
		order_date,
		row_number() over (partition by user_id order by order_date, order_id) as order_num,
		lag(order_date) over(partition by user_id order by order_date, order_id) as prev_order_date
from user_orders)
select order_num,
		count(order_id) as order_cnt,
		round(avg(order_date - prev_order_date),2) as avg_days_since_prev_order
from numbered_orders
group by order_num
order by order_num asc;
--------------------------------------------------
-- Запрос 4: когортный анализ по годам регистрации, конверсия в покупателя и средний LTV
select extract(year from reg_date) as reg_year,
		count(user_id) as total_users,
		count(case when total_orders > 0 then user_id end) as buyers_cnt,
		round(100.0*count(case when total_orders>0 then user_id end)/count(user_id),2) as reg_to_buyer_pct,
		round(avg(ltv),2) as avg_ltv_all_users,
		round(avg(case when total_orders>0 then ltv end),2) as avg_ltv_buyers_only
from users_cohorts
group by reg_year
order by reg_year;

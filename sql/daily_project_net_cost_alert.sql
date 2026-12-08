-- Daily project-level net spend alert (Asia/Shanghai timezone)
-- Replace <BILLING_PROJECT>, <BILLING_DATASET>, <BILLING_ID>, <PROJECT_ID>, and daily threshold (500).
WITH sku_daily AS (
  SELECT
    DATE(usage_start_time, 'Asia/Shanghai') AS usage_date,
    project.id AS project_id,
    service.description AS service_name,
    sku.description AS sku_description,
    SUM(cost) + SUM(
      IFNULL((SELECT SUM(c.amount) FROM UNNEST(credits) c), 0)
    ) AS net_cost_usd
  FROM `<BILLING_PROJECT>.<BILLING_DATASET>.gcp_billing_export_v1_<BILLING_ID>`
  WHERE DATE(usage_start_time, 'Asia/Shanghai') = CURRENT_DATE('Asia/Shanghai')
    AND project.id = '<PROJECT_ID>'
  GROUP BY 1, 2, 3, 4
),
project_daily AS (
  SELECT
    usage_date,
    project_id,
    SUM(net_cost_usd) AS project_total_usd
  FROM sku_daily
  GROUP BY 1, 2
  HAVING SUM(net_cost_usd) > 500
)
SELECT
  s.usage_date,
  s.project_id,
  ROUND(p.project_total_usd, 2) AS project_total_usd,
  s.service_name,
  s.sku_description,
  ROUND(s.net_cost_usd, 2) AS sku_net_cost_usd
FROM sku_daily s
JOIN project_daily p
  ON s.usage_date = p.usage_date
  AND s.project_id = p.project_id
ORDER BY s.net_cost_usd DESC
LIMIT 20;

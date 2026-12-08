# GCP GenAI 预算与 API 调用告警通用配置指南

> **覆盖服务**：Vertex AI (`aiplatform.googleapis.com`)、Gemini API (`generativelanguage.googleapis.com`)  
> **适用角色**：研发工程师、SRE / 运维、FinOps 成本管理员  
> **仓库内容**：三层防护通用配置指南 + 可一键部署的 Cloud Monitoring 告警策略 JSON 模板 + BigQuery 日上限 SQL

---

## 仓库目录结构

```text
gcp-genai-alerting-guide/
├── README.md                                                 # 本指南（完整三层防护方案）
├── policies/
│   ├── policy_a_explicit_cache_spike_promql.json             # 策略 A：显式缓存 Create/Update 突发告警 (PromQL)
│   ├── policy_b_cache_update_inference_ratio_promql.json     # 策略 B：续期/推理比值反模式告警 (含空分母修复)
│   ├── policy_c1_vertex_429_throttling.json                  # 策略 C1：Vertex AI 429 限流告警
│   ├── policy_c2_vertex_token_spike.json                     # 策略 C2：Vertex AI Token 吞吐突增告警
│   └── policy_c3_vertex_ttft_p95_3000ms.json                 # 策略 C3：Vertex AI TTFT P95 > 3000ms 告警
├── sql/
│   └── daily_project_net_cost_alert.sql                      # 2.3 节：BigQuery 项目级单日净费用上限查询
└── scripts/
    └── deploy_alerts.sh                                      # 一键部署全部 5 条 Cloud Monitoring 告警策略
```

---

## 1. 背景与三层防护架构总览

GCP 账单数据通常存在数小时的结算延迟，单靠传统月度预算告警无法在代码误配置（例如高频调用 `UpdateCachedContent` 续期导致显式缓存长期常驻、或异常循环拉高 Token 消耗）发生时第一时间止血。本指南提供一套通用的 **“财务兜底 + 实时 API 监控 + 代码规范”** 三层纵深防护框架，所有模板均使用通用占位符，并以显式缓存突发调用场景作为实战示例。

| 防线层级 | 核心工具 | 检测粒度 | 核心作用 |
| :--- | :--- | :--- | :--- |
| **防线一（财务兜底）** | Cloud Billing Anomalies、Budgets 与 BigQuery 定时查询 | 按日 / 按月 | 捕获单日费用异常突增、月度实际消耗与月底预测超支 |
| **防线二（事中拦截）** | Cloud Monitoring Alerting（`Consumed API` 与 `PublisherModel`） | **1–5 分钟级** | 实时拦截异常 API 调用（如缓存续期死循环）、429 限流、Token 突增与延迟劣化 |
| **防线三（事前预防）** | 缓存选型与生命周期编码规范 | 代码级 | 优先采用隐式缓存（$0 存储费）；显式缓存严格按需续期与主动释放 |

### 通用告警场景选型矩阵

| 风险场景 | 推荐工具 | 核心指标 / 数据源 | 典型告警响应时间 |
| :--- | :--- | :--- | :--- |
| 单日费用偏离基线突增 | Billing Cost Anomaly Detection | 结算账号日度费用模型 | 按日（通常次日） |
| 固定金额日上限精准拦截 | BigQuery Scheduled Query | Billing Export (`cost + credits`) | 1 小时级 |
| 月度实际或预测超支 | Billing Budgets | 项目 / 服务级月度费用 | 数小时级 |
| 显式缓存高频创建或续期 | Cloud Monitoring (PromQL / UI) | `serviceruntime.googleapis.com/api/request_count` | 1–5 分钟 |
| 模型 429 限流 / Token 突增 / TTFT 劣化 | Cloud Monitoring (`PublisherModel`) | `aiplatform.googleapis.com/publisher/online_serving/*` | 1–5 分钟 |

---

## 2. 防线一：GCP Billing 预算与单日异常费用告警

GCP Billing Budgets 原生周期支持按月（Monthly）、按季（Quarterly）、按年（Yearly）或固定自定义区间，不直接提供“滚动每日”周期。因此防范单日费用突增应组合使用 **Cost Anomaly Detection（每日异常检测）** 与 **月度低阈值/预测预算**；如需按固定美元日上限精准告警，可叠加 2.3 节的 BigQuery 定时查询方案。

### 2.1 开启每日异常费用检测（Cost Anomaly Detection，必开）

1. 登录 Google Cloud Console（需 **Billing Account Administrator** `roles/billing.admin` 权限），进入左侧导航 **Billing（结算）**，选择目标结算账号 `<BILLING_ACCOUNT_ID>`。
2. 在左侧菜单进入 **Cost control → Anomalies（异常）**（旧版界面位于 Cost optimization 下）。
3. 点击页面标题旁的 **Manage anomalies**（齿轮图标），配置全局异常阈值与通知规则：
   - **Project anomaly thresholds（项目级异常阈值）**：默认勾选 **Use auto-generated thresholds**（自适应阈值，无法手动修改）。如需自定义，**必须先取消勾选 `Use auto-generated thresholds`**，再填写 **Cost impact（绝对偏差）** 与 **Deviation %（相对偏差）**，例如设 **Cost impact = $200** 与 **Deviation % = 50%**（注意：两条阈值是 **AND 关系**，需同时满足才会触发；服务级早期异常在 **Service anomaly thresholds** 下由系统自动基于 Gross 估算费用检测，可在 **By service (Early signals)** 标签查看）。
   - **Notifications（通知方式）**：
     - **Email**：勾选接收角色（Billing admins、Essential contacts 或 Project owners），并选择单条即时发送或每日汇总。
     - **Pub/Sub**：连接 **Pub/Sub Topic** 对接飞书、企业微信或 Slack 值班机器人（如组织开启了 `iam.allowedPolicyMemberDomains` 限制，需为托管该 Topic 的项目配置豁免，否则 Billing 无法投递消息）。
4. 点击 **Save** 保存生效。

![Billing Cost control -> Anomalies 入口与 Manage anomalies 按钮](images/01-billing-anomalies-menu.png)
*图 1：在 Billing 左侧导航进入 Cost control → Anomalies，点击标题旁的 Manage anomalies 按钮。*

![Manage anomalies 阈值配置界面](images/02-manage-anomalies-thresholds.png)
*图 2：取消勾选 Use auto-generated thresholds 后，即可手动填写 Cost impact 与 Deviation %（两条阈值需同时满足）。*

### 2.2 配置项目级月度 Budget 阈值告警（含实际与预测）

1. 进入 **Billing → Cost control → Budgets & caps（预算和上限，旧版称 Budgets & alerts）**，点击顶部的 **+ Create new**（打开 `Create Budget` 向导）。
2. **1. Define（定义）**：
   - **Budget type**：生产 AI 业务务必选择 **Alerts only (available to all services)**（仅告警不停服；切勿误选 **Spend cap enforcement**，后者在达到 100% 时会自动暂停受支持的服务）。
   - **Name**：按 `<project-id>-ai-monthly-budget` 规范命名（例如 `my-genai-project-ai-monthly-budget`），点击 **Next**。
3. **2. Scope（范围）**：Time range 选择 **Monthly**；Projects 勾选目标 `<PROJECT_ID>`；Services 取消 `All services` 后勾选 **Vertex AI**（`services/C7E2-9256-1C43`）与 **Gemini API**（或保留 **All services** 覆盖全项目）。
4. **3. Amount（预算金额）**：选择 **Specified amount**，填入该项目月度预期预算上限（例如示例值 `$3,000`）。
5. **4. Actions（触发阈值规则）**：系统默认预填 `50%`、`90%`、`100%`（Actual）；生产环境推荐同时配置 Actual（实际花费）与 Forecasted（预测花费）：

| 阈值比例 | 触发类型 | 预警作用 |
| :--- | :--- | :--- |
| **20%** | Actual（实际） | 若单日突发大额异常消耗（如月预算 $3,000 时单日超 $600），第 1 天即触发预警 |
| **50%** | Actual（实际） | 月中常规消耗水位提醒 |
| **80%** | Actual & Forecasted | 实际接近上限，或按当前斜率预测月底将超支时提前预警 |
| **100%** | Actual & Forecasted | 达到或预测突破月度总预算，立即升级处理 |

6. **Manage notifications（通知设置）**：勾选 **Email alerts to billing admins and users**；如需发给研发/运维邮箱，勾选 **Link Monitoring email notification channels to this budget**，先点击 **Select a project** 选择创建了 Email 渠道的项目，再在 **Notification Channels** 下拉框中勾选第 5 节创建的 Email 渠道（单个 Budget 最多绑定 5 个 Email 渠道）；按需勾选 **Connect a Pub/Sub topic to this budget** 对接自动化止血脚本。
7. 点击 **Finish** 完成创建。

![Create Budget Define 步骤：选择 Alerts only](images/03-create-budget-define.png)
*图 3：在 Cost control → Budgets & caps 创建预算时，第 1 步 Define 务必选择 Alerts only，避免误选 Spend cap enforcement 导致自动停服。*

### 2.3 （可选）严格“单日固定美元上限”精准告警

如果财务或业务侧要求严格按指定时区（如北京时间）每日累计净花费触发告警（例如单日超过 `$500`），可在已开启 **Cloud Billing Export to BigQuery** 的数据集上配置每小时运行的 **Scheduled Query**（完整 SQL 见 [`sql/daily_project_net_cost_alert.sql`](sql/daily_project_net_cost_alert.sql)）：

> **注意**：必须先按项目维度汇总当日总净花费（含 `credits` 抵扣）判断是否超过阈值，再关联输出 Top SKU 明细；切勿直接在按 SKU 分组的查询上写 `HAVING SUM(cost) > 500`，否则当多个 SKU 各自未超 $500 但项目总和超限时会导致漏报。

```sql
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
```

---

## 3. 防线二：Cloud Monitoring 实时 API 与模型健康告警

操作前请先在 Google Cloud Console 左上角确认当前选中的项目为目标 `<PROJECT_ID>`。

### 3.1 通用指标选型原则

- **`Consumed API` (`consumed_api`)**：配合指标 `serviceruntime.googleapis.com/api/request_count`，通过 `resource.labels.service` 与 `resource.labels.method` 精确过滤任意控制面或数据面 API（如 `CreateCachedContent`、`UpdateCachedContent`、`BatchPredictionJob` 等），同时覆盖 Vertex AI 与 Gemini API 双通道。
- **`Vertex AI Model Garden Publisher Model` (`aiplatform.googleapis.com/PublisherModel`)**：专为 Vertex AI 托管大模型提供的细粒度业务遥测，支持按 `model_user_id`、`response_code`、`type`（`input` / `output`）以及 `explicit_caching` 标签直接观测 429 限流、Token 吞吐与首字延迟（TTFT）。

### 3.2 示例策略 A：显式缓存突发调用告警（`CreateCachedContent` / `UpdateCachedContent`）

#### 方式一：Console UI 点选配置
1. 进入 **Monitoring → Alerting**，点击 **+ CREATE POLICY**。
2. 点击 **Select a metric**，取消勾选顶部的 **Show only active resources & metrics**，搜索并选择 **Consumed API → Request count**（`serviceruntime.googleapis.com/api/request_count`）。
3. **Add filters**：
   - `service` `=~` `aiplatform\.googleapis\.com|generativelanguage\.googleapis\.com`
   - `method` `=~` `.*(CreateCachedContent|UpdateCachedContent)$`
4. **Transform data**：Rolling window `5 min`，Rolling window function `sum`，Time series aggregation `sum`，Group by `service`, `method`。
5. **Configure alert trigger**：Threshold，Any time series violates，Above threshold `100`（如业务已全面改用隐式缓存，建议设为 `10`），Retest window `0 min`。

#### 方式二：PromQL 一键配置（推荐，JSON 模板见 [`policies/policy_a_explicit_cache_spike_promql.json`](policies/policy_a_explicit_cache_spike_promql.json)）

在 **Create alerting policy** 页面左上方 **Policy configuration mode** 下将单选框从 `Builder` 切换为 **`PromQL`**，粘贴以下完整表达式（Evaluation interval 设 `1m`，Duration 设 `0m`）：

![Cloud Monitoring Create alerting policy：Builder 与 PromQL 切换入口](images/04-monitoring-create-policy.png)
*图 4：Create alerting policy 页面左上方的 Policy configuration mode（Builder / PromQL 切换）与 Select a metric 入口。*

```promql
sum by (service, method) (
  increase(
    serviceruntime_googleapis_com:api_request_count{
      monitored_resource="consumed_api",
      service=~"aiplatform\\.googleapis\\.com|generativelanguage\\.googleapis\\.com",
      method=~".*(CreateCachedContent|UpdateCachedContent)$"
    }[5m]
  )
) > 100
```

![策略 A 配置生效详情页：阈值线 100 与 JSON 导出入口](images/06-policy-a-details.png)
*图 5：策略 A 创建完成后的 Policy details 预览界面，可确认 Enabled 状态、阈值线（100）并一键导出 JSON 模板复用。*

### 3.3 示例策略 B：“续期次数 > 推理次数”反模式告警（专抓死循环续命）

监控过去 1 小时内 `UpdateCachedContent` 与推理总次数的比值：当比值超过 **50%** 且续期次数超过 **100 次**时立即触发告警（JSON 模板见 [`policies/policy_b_cache_update_inference_ratio_promql.json`](policies/policy_b_cache_update_inference_ratio_promql.json)）。

> **重要提示**：分母必须包含 `or vector(0)`。在夜间或低峰期没有推理流量时，`sum(increase(...))` 会返回空向量；若缺少 `or vector(0)`，`clamp_min(空向量, 1)` 仍为空向量，会导致“零推理 + 死循环续期”这一最危险场景静默漏报。

Evaluation interval 设 `5m`，Duration 设 `0m`：

```promql
(
  sum(
    increase(
      serviceruntime_googleapis_com:api_request_count{
        monitored_resource="consumed_api",
        service=~"aiplatform\\.googleapis\\.com|generativelanguage\\.googleapis\\.com",
        method=~".*UpdateCachedContent$"
      }[1h]
    )
  )
  /
  clamp_min(
    sum(
      increase(
        serviceruntime_googleapis_com:api_request_count{
          monitored_resource="consumed_api",
          service=~"aiplatform\\.googleapis\\.com|generativelanguage\\.googleapis\\.com",
          method=~".*(GenerateContent|StreamGenerateContent)$"
        }[1h]
      )
    ) or vector(0),
    1
  )
) > 0.5
and
sum(
  increase(
    serviceruntime_googleapis_com:api_request_count{
      monitored_resource="consumed_api",
      service=~"aiplatform\\.googleapis\\.com|generativelanguage\\.googleapis\\.com",
      method=~".*UpdateCachedContent$"
    }[1h]
  )
) > 100
```

### 3.4 示例策略 C：Vertex AI 主链路健康与用量告警（通用必配）

在 Console 中选择 Resource Type 时，请搜索完整名称 **Vertex AI Model Garden Publisher Model**（`aiplatform.googleapis.com/PublisherModel`）：

| 监控目标 | Cloud Monitoring Metric 名称 | 过滤与分组 | 建议阈值与单位 |
| :--- | :--- | :--- | :--- |
| **429 限流告警** | `aiplatform.googleapis.com/publisher/online_serving/model_invocation_count` | Filter `response_code = "429"`，按 `model_user_id` 分组 | 5 分钟 Sum > `50`（次） |
| **Token 吞吐突增** | `aiplatform.googleapis.com/publisher/online_serving/token_count` | 按 `model_user_id`、`type` 分组（可叠加 `explicit_caching` 标签观察显式缓存占比） | 5 分钟 Sum > 日常峰值的 3 倍（tokens） |
| **首字延迟（TTFT）劣化** | `aiplatform.googleapis.com/publisher/online_serving/first_token_latencies` | 按 `model_user_id` 取 Align P95 | **P95 > `3000` ms**（即 3 秒），持续 5 分钟 |

> **单位提醒**：`first_token_latencies` 的底层单位为**毫秒（`ms`）**，在阈值输入框中应填写 **`3000`**（代表 3 秒），切勿误填 `3` 导致 3ms 误报。

![策略 C3 TTFT P95 > 3000ms 详情页](images/07-policy-c3-ttft-details.png)
*图 6：策略 C3（TTFT P95 劣化告警）生效后的详情页，确认 Threshold value 为 3000 ms、Retest window 为 5 min。*

### 3.5 CLI 一键批量部署

使用仓库内置脚本 [`scripts/deploy_alerts.sh`](scripts/deploy_alerts.sh) 可一键将全部 5 条策略部署到任意 GCP 项目：

```bash
chmod +x scripts/deploy_alerts.sh
./scripts/deploy_alerts.sh \
  --project "<PROJECT_ID>" \
  --channel "projects/<PROJECT_ID>/notificationChannels/<CHANNEL_ID>"
```

---

## 4. 防线三：成本防呆与生命周期编码规范（以显式缓存为例）

### 4.1 显式缓存盈亏平衡测算（以 `gemini-3.1-flash-lite-preview` 目录价为例）

| 计费项 | 官方目录价参考（Gemini API） | Vertex AI 计费说明 | 说明 |
| :--- | :--- | :--- | :--- |
| 显式缓存存储费 | $1.00 / 1M tokens / 小时 | 按 Vertex AI 官方价目表与合同折扣 | 按实际存活时长连续计费 |
| 常规 Input Token | $0.25 / 1M tokens | 按 Vertex AI 官方价目表与合同折扣 | 未命中缓存时的输入费用 |
| Cached Input 读取 | $0.025 / 1M tokens | 按 Vertex AI 官方价目表与合同折扣 | 每次命中节省 $0.225 / 1M tokens |

- **盈亏平衡点**：存储 1M tokens 1 小时需花费 `$1.00`，每次缓存命中节省 `$0.225`，因此 **每存储 1 小时至少需被命中读取 4.5 次（每 24 小时至少 107 次）**，显式缓存才具备成本优势。
- **选型建议**：常规、单用户或中低频复用场景直接使用 **Vertex AI 隐式缓存（Implicit Caching）**，$0 存储费且零运维风险；仅当存在全站共享、超高频公共大前缀（> 5 次/小时）时才启用显式缓存，并严格限制全局活跃缓存对象数量。

### 4.2 显式缓存代码防呆 4 条铁律

1. **禁止无条件续期**：客户端本地（或 Redis）记录每个缓存的 `expire_time`，**仅当 `now > expire_time - 2分钟` 且有真实业务请求命中时**，才触发 1 次 `UpdateCachedContent`。
2. **严禁后台定时保活所有历史缓存**：避免已结束会话的缓存沦为“僵尸常驻对象”。
3. **并发续期加锁**：多实例高并发场景对同一缓存对象的续期动作加分布式锁（或本地节流），防止并发重复调用 `UpdateCachedContent`。
4. **短初始 TTL + 主动删除**：初始 TTL 建议设在 **5–15 分钟**；会话或批处理任务结束时主动调用 `DeleteCachedContent` 立即释放计费。

---

## 5. 通知渠道对接与通用上线验收清单

### 5.1 配置 Notification Channels（邮件）

1. 进入 **Monitoring → Alerting → Edit notification channels**。
2. 找到 **Email** 区域，点击右侧 **Add New**，填写研发 On-call 邮件组、项目 Owner 与 FinOps 负责人邮箱并点击 **Save**（建议至少配置 2 个独立邮箱或邮件组，避免单点漏报）。

![Cloud Monitoring Notification channels Email 配置入口](images/05-monitoring-notification-channels.png)
*图 7：在 Observability / Monitoring → Detect → Alerting → Edit notification channels 中滚动至 Email 区域，点击右侧 Add New。*

### 5.2 通用上线验收清单

- [ ] **渠道连通性验证**：在 Notification Channels 页面确认目标 Email 渠道已生效，并在测试策略触发后确认所有收件邮箱均成功收到告警邮件。
- [ ] **历史异常回放验证**：在 **Monitoring → Explore → Metrics explorer** 点击右侧 **`<> PromQL`** 粘贴 3.2 节表达式，拉取过去 7 天或历史异常时间窗口，确认曲线能清晰还原调用峰值。

![Metrics explorer PromQL 历史回放验证界面](images/08-metrics-explorer-promql.png)
*图 8：在 Monitoring → Explore → Metrics explorer 中选择时间范围并点击右侧 <> PromQL 按钮，粘贴表达式回放历史调用曲线。*
- [ ] **策略触发演练**：在策略预览视图（Policy preview）中确认阈值线与单位（尤其确认 TTFT 阈值为 `3000` ms）；必要时在测试项目临时调低阈值并发送测试请求，验证告警触发与恢复全链路。
- [ ] **旧通道残留清理确认**：业务从 AI Studio 迁移至 Vertex AI 后，核查代码库与定时任务中是否仍有指向 `generativelanguage.googleapis.com` 的脚本，确保旧通道费用彻底归零。
- [ ] **Billing 预算与异常规则生效**：确认目标项目的 Cost Anomaly Detection 与 Monthly Budget 均已绑定正确的通知邮箱或 Pub/Sub 通道。

---

## 6. 额外成本说明

- **底层系统指标采集（`serviceruntime`、`aiplatform/PublisherModel`）**：**$0（免费）**。
- **Billing Budgets & Cost Anomaly Detection**：**$0（免费）**。
- **Cloud Monitoring 告警策略**：官方规则为 `$0.35 / 月 / 指标引用 + $0.50 / 百万返回数据点`，**不早于 2027-09-01 开始收费**（当前 $0；未来计费后这 5 条低基数策略合计也仅约 $2–$3/月）。
- **可选增强项**：BigQuery 定时查询每月前 1 TiB 扫描免费；1 秒级 *Inference Request Metadata Logging* 仅在主动开启时按 Cloud Logging 写入量计费（超出每月 50 GiB 免费额度后 $0.50/GiB）。

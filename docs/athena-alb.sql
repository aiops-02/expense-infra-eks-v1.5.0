-- ALB access logs in Athena: SQL over the gzip files in S3. Optional, by hand; NOT created by Terraform.
--
-- When: questions over many requests ("p99 of the ALB's target time per minute today", "the 10 slowest
-- requests and their trace ids"). For ONE request, scripts/alb-request.sh is quicker.
-- Cost: Athena bills per data scanned; partition projection (day) keeps each query to the days in WHERE.
--
-- Before running: replace in the two LOCATIONs
--   <BUCKET>   terraform output alb_logs_bucket   (expense-alb-logs-<account>-<region>)
--   <ACCOUNT>  your account id
--   <REGION>   aws_region (e.g. us-east-1)
-- Athena console -> Query editor -> set a query result location (any S3 bucket of yours) -> run.
-- Clean up: DROP TABLE alb_access_logs;  (the log files stay; the lifecycle rule deletes them after 7 days)
--
-- Table definition: AWS's documented ALB access-log table (RegexSerDe + partition projection on the
-- yyyy/MM/dd path). The regex was checked against AWS's sample log lines, including a -1 line
-- (no target reached). The last column, rest, holds any fields AWS adds later.

CREATE EXTERNAL TABLE IF NOT EXISTS alb_access_logs (
  type                     string,
  time                     string,
  elb                      string,
  client_ip                string,
  client_port              int,
  target_ip                string,
  target_port              int,
  request_processing_time  double,
  target_processing_time   double,
  response_processing_time double,
  elb_status_code          int,
  target_status_code       string,
  received_bytes           bigint,
  sent_bytes               bigint,
  request_verb             string,
  request_url              string,
  request_proto            string,
  user_agent               string,
  ssl_cipher               string,
  ssl_protocol             string,
  target_group_arn         string,
  trace_id                 string,
  domain_name              string,
  chosen_cert_arn          string,
  matched_rule_priority    string,
  request_creation_time    string,
  actions_executed         string,
  redirect_url             string,
  error_reason             string,
  target_port_list         string,
  target_status_code_list  string,
  classification           string,
  classification_reason    string,
  rest                     string
)
PARTITIONED BY (day string)
ROW FORMAT SERDE 'org.apache.hadoop.hive.serde2.RegexSerDe'
WITH SERDEPROPERTIES (
  'serialization.format' = '1',
  'input.regex' = '([^ ]*) ([^ ]*) ([^ ]*) ([^ ]*):([0-9]*) ([^ ]*)[:-]([0-9]*) ([-.0-9]*) ([-.0-9]*) ([-.0-9]*) (|[-0-9]*) (-|[-0-9]*) ([-0-9]*) ([-0-9]*) "([^ ]*) (.*) (- |[^ ]*)" "([^"]*)" ([A-Z0-9-_]+) ([A-Za-z0-9.-]*) ([^ ]*) "([^"]*)" "([^"]*)" "([^"]*)" ([-.0-9]*) ([^ ]*) "([^"]*)" "([^"]*)" "([^ ]*)" "([^ ]*)" "([^ ]*)" "([^ ]*)" "([^ ]*)" ?(.*)'
)
LOCATION 's3://<BUCKET>/alb/AWSLogs/<ACCOUNT>/elasticloadbalancing/<REGION>/'
TBLPROPERTIES (
  'projection.enabled'        = 'true',
  'projection.day.type'       = 'date',
  'projection.day.range'      = '2026/01/01,NOW',
  'projection.day.format'     = 'yyyy/MM/dd',
  'projection.day.interval'   = '1',
  'projection.day.interval.unit' = 'DAYS',
  'storage.location.template' = 's3://<BUCKET>/alb/AWSLogs/<ACCOUNT>/elasticloadbalancing/<REGION>/${day}'
);

-- Times are in SECONDS. -1 = the ALB couldn't reach a target (or the target closed the connection):
-- left out of the averages below, counted separately.

-- 1. The target's time per minute (pod + network from the ALB): average and p99, today.
--    Compare with CloudWatch TargetResponseTime (Expense / Request journey -> ALB).
SELECT date_trunc('minute', from_iso8601_timestamp(time))             AS minute,
       count(*)                                                       AS requests,
       round(avg(target_processing_time) FILTER (WHERE target_processing_time >= 0) * 1000, 1) AS target_avg_ms,
       round(approx_percentile(target_processing_time, 0.99) FILTER (WHERE target_processing_time >= 0) * 1000, 1) AS target_p99_ms,
       count_if(target_processing_time = -1)                          AS no_target
FROM alb_access_logs
WHERE day = date_format(current_date, '%Y/%m/%d')
GROUP BY 1
ORDER BY 1;

-- 2. The ALB's OWN time per minute: request_processing_time + response_processing_time.
--    Usually well under 1 ms; large values = the ALB or the client side, not our pods.
SELECT date_trunc('minute', from_iso8601_timestamp(time))                                   AS minute,
       round(avg(request_processing_time + response_processing_time) * 1000, 2)             AS alb_own_avg_ms,
       round(approx_percentile(request_processing_time + response_processing_time, 0.99) * 1000, 2) AS alb_own_p99_ms
FROM alb_access_logs
WHERE day = date_format(current_date, '%Y/%m/%d')
  AND request_processing_time >= 0 AND response_processing_time >= 0
GROUP BY 1
ORDER BY 1;

-- 3. The 10 slowest requests today, with their trace id: paste the Root=1-... part into
--    scripts/alb-request.sh, or search the frontend's log: {namespace="expense"} |= "<1-...>"
SELECT time,
       request_verb,
       request_url,
       elb_status_code,
       target_status_code,
       round(target_processing_time * 1000, 1) AS target_ms,
       trace_id
FROM alb_access_logs
WHERE day = date_format(current_date, '%Y/%m/%d')
  AND target_processing_time >= 0
ORDER BY target_processing_time DESC
LIMIT 10;

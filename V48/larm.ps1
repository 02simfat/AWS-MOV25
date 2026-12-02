#Requires -Version 7
# Novatrix alarms (v48). Creates the SNS topic novatrix-larm (if it does not exist)
# and four CloudWatch alarms that mail the topic on ALARM and on OK.
# Run it again after a change: put-metric-alarm updates an alarm with the same name.
# The e-mail subscription is made by hand once, so no address is stored in the repo.

$asg = "novatrix-web-asg"
# Dimensions for the load balancer alarm: the end of the target group ARN and of the ALB ARN
$tg  = "targetgroup/novatrix-web-tg/3235fc5c700a956f"
$alb = "app/novatrix-alb/3da018c5b2921827"

# create-topic returns the existing topic if it is already there
$topic = aws sns create-topic --name novatrix-larm --query TopicArn --output text
Write-Host "Topic: $topic"

# 1. CPU for the whole group. Scaling aims at 50 %, so over 70 % means scaling does not keep up
aws cloudwatch put-metric-alarm --alarm-name novatrix-cpu-hog `
  --alarm-description "Average CPU in $asg over 70 % for 5 min. Check Activity: is the group at max 4?" `
  --namespace AWS/EC2 --metric-name CPUUtilization `
  --dimensions "Name=AutoScalingGroupName,Value=$asg" `
  --statistic Average --period 300 --evaluation-periods 1 `
  --threshold 70 --comparison-operator GreaterThanThreshold `
  --alarm-actions $topic --ok-actions $topic

# 2. Memory: the worst server in the group (Maximum), from the CloudWatch agent
aws cloudwatch put-metric-alarm --alarm-name novatrix-minne `
  --alarm-description "A server in $asg uses over 85 % memory. Check which server and what uses the memory." `
  --namespace CWAgent --metric-name mem_used_percent `
  --dimensions "Name=AutoScalingGroupName,Value=$asg" `
  --statistic Maximum --period 300 --evaluation-periods 1 `
  --threshold 85 --comparison-operator GreaterThanThreshold `
  --alarm-actions $topic --ok-actions $topic

# 3. Disk on / : the worst server in the group, from the CloudWatch agent
aws cloudwatch put-metric-alarm --alarm-name novatrix-disk `
  --alarm-description "A server in $asg has / over 85 % full. Check which files grow, e.g. logs." `
  --namespace CWAgent --metric-name disk_used_percent `
  --dimensions "Name=AutoScalingGroupName,Value=$asg" `
  --statistic Maximum --period 300 --evaluation-periods 1 `
  --threshold 85 --comparison-operator GreaterThanThreshold `
  --alarm-actions $topic --ok-actions $topic

# 4. Unhealthy targets: at least one sick server for 3 minutes in a row.
#    No data means no sick servers, so missing data counts as OK (notBreaching)
aws cloudwatch put-metric-alarm --alarm-name novatrix-unhealthy `
  --alarm-description "At least one server in novatrix-web-tg is unhealthy for 3 min. Read Reason under Targets." `
  --namespace AWS/ApplicationELB --metric-name UnHealthyHostCount `
  --dimensions "Name=TargetGroup,Value=$tg" "Name=LoadBalancer,Value=$alb" `
  --statistic Maximum --period 60 --evaluation-periods 3 --datapoints-to-alarm 3 `
  --threshold 1 --comparison-operator GreaterThanOrEqualToThreshold `
  --treat-missing-data notBreaching `
  --alarm-actions $topic --ok-actions $topic

aws cloudwatch describe-alarms --alarm-name-prefix novatrix- `
  --query "MetricAlarms[].[AlarmName,MetricName,Statistic,Threshold,StateValue]" --output table

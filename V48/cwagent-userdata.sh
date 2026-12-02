#!/bin/bash
# User data for novatrix-web-lt version 2. Runs once when a new server starts.
# The AMI from v47 already has WordPress, so this only adds the CloudWatch agent.
# Log: /var/log/cloud-init-output.log
set -euxo pipefail
dnf install -y amazon-cloudwatch-agent
# Fetch the config from Parameter Store and start the agent
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -s -c ssm:AmazonCloudWatch-novatrix

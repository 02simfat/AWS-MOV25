# AWS - Uppgift 7 (V48)

**Monitorering och cloud native**

- **Namn:** Simon Fatty
- **Kurs:** Amazon Web Services, MOV25
- **Repo:** https://github.com/02simfat/AWS-MOV25 (dokumentationen ligger i mappen `V48`)
- **Datum:** 2026-12-02

## Sammanfattning

Novatrix WordPress-sajt övervakas nu centralt med **CloudWatch**. En agent på varje server skickar **minne, disk och Apache-loggar**, och **CPU** kommer från EC2. Fyra **larm** på hela Auto Scaling-gruppen mailar via **SNS** både när något går fel och när det är över. Jag testade kedjan ända fram till inkorgen. En **dashboard** visar läget, och med **Logs Insights** kan jag söka i alla servrars loggar på en gång. Rollen ändrades med kod (`webb.yaml`), larmen skapas med ett skript (`larm.ps1`), och resten gjordes i konsolen. Till sist beskriver jag en **cloud native-strategi** i steg för Novatrix.

## Innehåll

1. Arkitektur
2. Delmoment 1: Repo
3. Delmoment 2: Central monitorering (rättighet, agent, larm, dashboard)
4. Delmoment 3: Central loggning (log groups, Logs Insights)
5. Delmoment 4: Cloud native-strategi
6. Delmoment 5: Varför central monitorering är väsentlig
7. Problem och lösning
8. Kostnad och städning

---

## Arkitektur

![Så hänger monitoreringen ihop](Bilder-v48/17-overvakning.png)

**Från server till inkorg:**

1. En ny server startar från launch templaten `novatrix-web-lt` **version 2**.
2. User data installerar CloudWatch-agenten.
3. Agenten hämtar sin konfiguration från Parameter Store (`AmazonCloudWatch-novatrix`).
4. Agenten skickar minne och disk till `CWAgent`, och Apache-loggarna till `/novatrix/httpd/...`.
5. Larmen läser **gruppens** värden. Byter ett larm tillstånd skickar SNS-topicet `novatrix-larm` ett mail.

---

## Delmoment 1: Repo

```
V48/
├── natverk.yaml          oförändrad från V47
├── data.yaml             oförändrad från V47
├── webb.yaml             ändrad: rollen får CloudWatchAgentServerPolicy
├── agent-config.json     agentens konfiguration (värdet i Parameter Store)
├── cwagent-userdata.sh   user data i launch template version 2
├── larm.ps1              SNS-topicet och de fyra larmen
├── Bilder-v48/
└── README.md
```

Jag kopierade templaterna från V47 till V48 innan jag ändrade något. Då finns V47 kvar som den lämnades in. Varje steg är en egen commit: kopian, rollen, agentens konfiguration och user data, larmen och sist bilderna och README.

**Inga lösenord och inga e-postadresser finns i repot.** E-postprenumerationen gjordes för hand, en gång, och finns bara i AWS.

---

## Delmoment 2: Central monitorering

### Rättigheten i webb.yaml (kod)

Agenten kör på servern och använder serverns roll. Rollen behöver därför få skicka mätvärden och loggar. Jag lade till AWS färdiga policy under `WebRole`:

```yaml
      # v48: lets the CloudWatch agent send metrics and logs, and read its
      # config from Parameter Store (only parameters named AmazonCloudWatch-*)
      ManagedPolicyArns:
        - arn:aws:iam::aws:policy/CloudWatchAgentServerPolicy
```

| Policyn tillåter | Varför |
|---|---|
| `cloudwatch:PutMetricData` | Skicka minne och disk |
| `logs:CreateLogStream`, `logs:PutLogEvents` m.fl. | Skicka Apache-loggarna |
| `ssm:GetParameter` på `AmazonCloudWatch-*` | Läsa sin konfiguration, **bara** parametrar med det namnet (least privilege) |

Jag körde först ett change set för att se vad som skulle hända:

```powershell
aws cloudformation deploy --template-file webb.yaml --stack-name novatrix-webb `
  --capabilities CAPABILITY_NAMED_IAM --no-execute-changeset
```

Change setet visade **Modify** på `WebRole` med **Replacement False**. Rollen uppdateras alltså på plats och servrarna behåller den. Sedan körde jag Execute, och stacken blev `UPDATE_COMPLETE`.

![Change set: Modify på WebRole](Bilder-v48/01-change-set-webb.png)

### Agentens konfiguration (Parameter Store)

Konfigurationen säger **vad** agenten ska mäta och **vilka loggar** den ska skicka. Den ligger som parametern `AmazonCloudWatch-novatrix` (Standard, String) i Parameter Store. Då hämtar varje ny server samma konfiguration, och jag kan ändra den på ett ställe.

`agent-config.json`:

```json
{
  "agent": {
    "metrics_collection_interval": 60,
    "run_as_user": "root"
  },
  "metrics": {
    "namespace": "CWAgent",
    "append_dimensions": {
      "AutoScalingGroupName": "${aws:AutoScalingGroupName}",
      "InstanceId": "${aws:InstanceId}"
    },
    "aggregation_dimensions": [["AutoScalingGroupName"]],
    "metrics_collected": {
      "mem": {
        "measurement": ["mem_used_percent"]
      },
      "disk": {
        "measurement": ["used_percent"],
        "resources": ["/"],
        "drop_device": true
      }
    }
  },
  "logs": {
    "logs_collected": {
      "files": {
        "collect_list": [
          {
            "file_path": "/var/log/httpd/access_log",
            "log_group_name": "/novatrix/httpd/access",
            "log_stream_name": "{instance_id}"
          },
          {
            "file_path": "/var/log/httpd/error_log",
            "log_group_name": "/novatrix/httpd/error",
            "log_stream_name": "{instance_id}"
          }
        ]
      }
    }
  }
}
```

| Del | Vad den gör |
|---|---|
| `metrics_collection_interval: 60` | Mäter en gång i minuten |
| `append_dimensions` | Märker varje värde med gruppens namn och serverns id |
| `aggregation_dimensions` | Räknar **också** ut ett värde för hela gruppen. Det är det värdet larmen använder. |
| `mem_used_percent` | Hur många procent av minnet som används |
| `disk ... "/"` | Hur full rotdisken är |
| `logs ... collect_list` | Apaches två loggar, en log stream per server (`{instance_id}`) |

![Parametern i Parameter Store](Bilder-v48/02-parameter-store.png)

**Varför behövs en agent?** EC2 mäter servern **utifrån**. CPU syns därför utan agent, men inte hur mycket minne eller disk som används **inuti** servern. Det kan bara något som kör på servern se.

### Agenten på alla servrar (launch template version 2)

Servrarna startas av Auto Scaling-gruppen, så agenten måste komma med när en **ny** server startar. Jag gjorde en ny version av launch templaten med den här user datan:

`cwagent-userdata.sh`:

```bash
#!/bin/bash
# User data for novatrix-web-lt version 2. Runs once when a new server starts.
# The AMI from v47 already has WordPress, so this only adds the CloudWatch agent.
# Log: /var/log/cloud-init-output.log
set -euxo pipefail
dnf install -y amazon-cloudwatch-agent
# Fetch the config from Parameter Store and start the agent
/opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -s -c ssm:AmazonCloudWatch-novatrix
```

| Rad | Vad den gör |
|---|---|
| `set -euxo pipefail` | Stoppar vid första fel och skriver ut varje kommando i loggen |
| `dnf install -y amazon-cloudwatch-agent` | Installerar agenten |
| `-a fetch-config ... -c ssm:AmazonCloudWatch-novatrix` | Hämtar konfigurationen från Parameter Store |
| `-s` | Startar agenten direkt |

Version 2 har samma AMI, key pair, security group och roll som version 1, plus user datan. Jag satte version 2 som **default**. Annars hade gruppen fortsatt att starta servrar utan agent.

![Launch template version 2 som default](Bilder-v48/04-launch-template-v2.png)

**Instance refresh.** Servrarna som redan körde kom från version 1. Med en instance refresh (minsta friska andel 50 %) byttes de ut **en i taget**, så sajten var uppe hela tiden. Min vakt fick svar `200` hela vägen, från 13:07:30 till 13:10:56.

![Instance refresh Successful](Bilder-v48/05-instance-refresh.png)

![Vakten under instance refresh](Bilder-v48/06-vakt-under-refresh.png)

### Kontroll: kommer det data?

Under `CWAgent` finns både `mem_used_percent` och `disk_used_percent`:

- **med en dimension** (bara `AutoScalingGroupName`): gruppens värde, som larmen använder
- **med flera dimensioner** (även `InstanceId`): ett värde per server, för felsökning

Log groupen `/novatrix/httpd/access` har en log stream per server: `i-0bd16221b39546a55` och `i-0f949cdee84ab5d71`.

![CWAgent-mätvärden och log streams](Bilder-v48/07-cwagent-och-loggar.png)

### Larm (larm.ps1)

Larmen skapas med ett PowerShell-skript. Då kan de skapas igen likadant, och `put-metric-alarm` uppdaterar ett larm som redan finns med samma namn. Först skapas SNS-topicet `novatrix-larm`, sedan de fyra larmen.

`larm.ps1`:

```powershell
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
```

**Varför de här trösklarna?**

| Larm | Villkor | Varför |
|---|---|---|
| `novatrix-cpu-hog` | CPU, **Average** > 70 % i 5 min | Skalningen siktar på 50 %. Över 70 % betyder att skalningen inte hinner med, eller att gruppen redan har max 4 servrar. |
| `novatrix-minne` | Minne, **Maximum** > 85 % | En t3.micro har bara 1 GB minne. Tar det slut blir WordPress långsamt eller kraschar. |
| `novatrix-disk` | Disk `/`, **Maximum** > 85 % | Blir disken full kan Apache inte skriva loggar och WordPress kan sluta fungera. |
| `novatrix-unhealthy` | Minst 1 sjuk server, 3 minuter i rad | Det här märker besökarna. 3 minuter gör att en kort topp, t.ex. när en ny server startar, inte larmar. Ingen data = inga sjuka servrar, därför `notBreaching`. |

**Viktiga val:**

- **Alla larm gäller gruppen, aldrig en enskild server.** Servrarna byts ut, men gruppen finns kvar. Ett larm på en server slutar fungera när servern avslutas.
- **Maximum för minne och disk.** Average hade gömt en full server bland friska. Maximum visar den **sämsta** servern.
- **Varje larm har en åtgärd** i beskrivningen. Den står i mailet, så den som får larmet vet vad den ska göra.
- **Mail även vid OK** (`--ok-actions`). Då vet jag när problemet är över.

Resultat från `describe-alarms` (alla fyra är `OK`):

```
-----------------------------------------------------------------------
|                           DescribeAlarms                            |
+---------------------+----------------------+----------+-------+-----+
|  novatrix-cpu-hog   |  CPUUtilization      |  Average |  70.0 |  OK |
|  novatrix-disk      |  disk_used_percent   |  Maximum |  85.0 |  OK |
|  novatrix-minne     |  mem_used_percent    |  Maximum |  85.0 |  OK |
|  novatrix-unhealthy |  UnHealthyHostCount  |  Maximum |  1.0  |  OK |
+---------------------+----------------------+----------+-------+-----+
```

![Larmen direkt efter larm.ps1](Bilder-v48/09-larm.png)

Prenumerationen på topicet är **bekräftad** (Confirmed). Utan bekräftelse skickar SNS inga mail.

![SNS-prenumerationen bekräftad](Bilder-v48/08-sns-bekraftad.png)

### Test av larmkedjan

Ett larm är bara värt något om mailet faktiskt kommer fram. Jag tvingade CPU-larmet till ALARM:

```powershell
aws cloudwatch set-alarm-state --alarm-name novatrix-cpu-hog --state-value ALARM --state-reason "Test av larmkedjan"
```

Historiken visar hela kedjan:

```powershell
aws cloudwatch describe-alarm-history --alarm-name novatrix-cpu-hog --history-item-type StateUpdate --max-items 5 --query "AlarmHistoryItems[].[Timestamp,HistorySummary]" --output table
```

```
-------------------------------------------------------------------------------------
|                                DescribeAlarmHistory                               |
+------------------------------------+----------------------------------------------+
|  2026-12-02T13:42:05.088000+01:00  |  Alarm updated from ALARM to OK              |
|  2026-12-02T13:40:57.501000+01:00  |  Alarm updated from OK to ALARM              |
|  2026-12-02T13:40:11.466000+01:00  |  Alarm updated from INSUFFICIENT_DATA to OK  |
+------------------------------------+----------------------------------------------+
```

| Tid | Vad hände |
|---|---|
| 13:40:11 | Larmet fick sin första data och gick till **OK** |
| 13:40:57 | Mitt test satte det till **ALARM**. Mailet "ALARM: novatrix-cpu-hog" kom. |
| 13:42:05 | CloudWatch kollade det riktiga värdet (1,48 %) och satte tillbaka **OK**. Mailet "OK" kom. |

Larmet kollas **varje minut**. Därför kom OK redan efter ungefär 1 minut, och inte efter 5.

![Mailen i inkorgen](Bilder-v48/10-mail-inkorg.png)

![ALARM-mailet från testet](Bilder-v48/11-mail-alarm.png)

![OK-mailet efter testet](Bilder-v48/12-mail-ok.png)

![Larmhistoriken](Bilder-v48/13-larmhistorik.png)

**Därför kom 4 OK-mail direkt.** Ett nytt larm börjar i `INSUFFICIENT_DATA` ("vet inte än"). Agenten skickade redan data, så alla fyra gick till OK inom en minut och mailade. Mailen visade de riktiga värdena:

| Larm | Värde | Tröskel |
|---|---|---|
| CPU (gruppen, Average) | 1,5 % | 70 % |
| Minne (sämsta servern) | 31,4 % | 85 % |
| Disk (sämsta servern) | 27,8 % | 85 % |
| Sjuka servrar | 0 | 1 |

Tiderna i mailen är i UTC. Svensk tid är UTC + 1.

### Dashboard novatrix-drift

Dashboarden svarar på frågan **"Mår Novatrix bra?"**. Larmen ligger överst, så jag ser direkt om något är fel. Detaljerna ligger under.

| Widget | Mätvärde | Statistik |
|---|---|---|
| Alarm status | De fyra larmen | – |
| Line | `CPUUtilization` för gruppen | Average |
| Line | `mem_used_percent` och `disk_used_percent` för gruppen | Maximum |
| Line | `HealthyHostCount` och `UnHealthyHostCount` | Average |
| Number | `RequestCount` för `novatrix-alb` | Sum |

![Dashboard novatrix-drift](Bilder-v48/14-dashboard.png)

Instance refreshen syns i graferna (ca 12:05 UTC). `HealthyHostCount` dippar och `UnHealthyHostCount` går kort upp när en ny server startar. Minneslinjen börjar om, eftersom det är nya servrar.

---

## Delmoment 3: Central loggning

### Log groups med lagringstid

Jag skapade båda log groups **innan** agenten startade, med lagringstid **14 dagar**:

| Log group | Innehåll | Lagring |
|---|---|---|
| `/novatrix/httpd/access` | Varje besök: sida, statuskod, tid | 14 dagar |
| `/novatrix/httpd/error` | Fel från Apache och PHP | 14 dagar |

Hade agenten skapat dem själv hade de fått **Never expire**, och då växer kostnaden hela tiden. Namnen måste vara exakt samma som i `agent-config.json`.

![Log groups med 14 dagars lagring](Bilder-v48/03-log-groups.png)

Loggarna ligger kvar i CloudWatch även när en server avslutas. Vid instance refreshen byttes båda servrarna ut, men deras loggrader finns kvar.

### Logs Insights

Med Logs Insights söker jag i **alla servrars** loggar med en enda fråga. Före frågorna öppnade jag sajten några gånger, och en sida som inte finns (`/finns-inte`).

**Fråga 1: antal svar per statuskod** (senaste 3 timmarna)

```
filter @message not like /ELB-HealthChecker/
| parse @message '* - - [*] "* * *" * * *' as ip, time, method, path, proto, status, bytes, rest
| stats count(*) as requests by status
```

| Rad | Vad den gör |
|---|---|
| `filter` | Tar bort lastbalanserarens health checks. De skulle annars dränka de riktiga besöken. |
| `parse` | Delar upp loggraden i fält. Varje `*` får ett namn, t.ex. `status`. |
| `stats` | Räknar raderna, grupperat per statuskod |

Resultat:

```
status   requests
200      180
404      12
```

Loggen hade **674 rader**. Bara **192** var riktiga besök, så **482 rader** (ungefär 7 av 10) var health checks. Det visar varför filtret behövs.

![Logs Insights: per statuskod](Bilder-v48/15-logs-insights-status.png)

**Fråga 2: antal svar per server** (samma fråga, bara sista raden ändrad)

```
| stats count(*) as requests by @logStream
```

Resultat:

```
@logStream             requests
i-0f949cdee84ab5d71    120
i-0bd16221b39546a55    75
```

Båda servrarna har fått besök, så lastbalanseraren delar upp trafiken. Det är inte exakt hälften var, eftersom servrarna byttes ut **en i taget** under instance refreshen. Den server som startade först tog all trafik en stund.

![Logs Insights: per server](Bilder-v48/16-logs-insights-server.png)

I konsolens nya Log Analytics lägger AWS själv till en `SOURCE`-rad med log groupens ARN. Där står kontonumret, så det är maskat som `<konto>` i bilderna.

---

## Delmoment 4: Cloud native-strategi

Jag har valt att **beskriva en strategi** i steg, inte bygga den.

### Var Novatrix står i dag

Mycket sköts redan av AWS:

| Del | Tjänst | Sköter Novatrix det själva? |
|---|---|---|
| Databasen | RDS | Nej |
| Filerna (`wp-content`) | EFS | Nej |
| Databaslösenordet | Secrets Manager | Nej |
| Trafiken | Application Load Balancer | Nej |
| Skalning och självläkning | Auto Scaling | Nej |
| **Webbservrarna** | EC2 med egen AMI | **Ja:** operativsystem, Apache, PHP och AMI |

Webbservrarna är det enda Novatrix fortfarande sköter själva. Därför börjar jag där.

### Steg 1: WordPress i container på ECS Fargate

Jag skulle börja med att flytta WordPress till **containers med ECS**, snarare än till Lambda. WordPress är en webbapplikation som behöver köra en webbserver hela tiden och kommunicera med en databas. Med containers kan Novatrix:

- paketera WordPress
- köra flera identiska instanser
- skala upp och ner
- uppdatera och distribuera nya versioner enklare

**Tjänster:**

| Tjänst | Vad den gör för Novatrix |
|---|---|
| **ECR** | Lagrar avbilden med WordPress, Apache och PHP. Avbilden byggs från en `Dockerfile`. |
| **ECS task definition** | Säger vilken avbild, hur mycket CPU och minne, vilken roll, och att EFS ska monteras |
| **ECS service på Fargate** | Håller t.ex. 2 containrar igång bakom `novatrix-alb` och startar nya om en kraschar. Fargate betyder att det inte finns någon EC2-server att sköta. |
| **RDS, EFS, Secrets Manager, ALB** | Samma som i dag. Därför är steget litet. |
| **CloudWatch** | ECS skickar CPU och minne per service, och containerns loggar hamnar i CloudWatch Logs. Larmen och dashboarden flyttas med. |

**Vad det ger:**

- **Drift:** ingen AMI att bygga om och inget operativsystem att uppdatera. I V47 såg jag att AMI:n måste göras om när datastacken byggs om. Det försvinner.
- **Nya versioner:** en ny avbild, sedan byts containrarna en i taget, ungefär som instance refresh men snabbare, eftersom en container startar på sekunder.
- **Skalbarhet:** ECS kan skala antalet containrar på CPU, precis som gruppen gör i dag.
- **Kostnad:** Fargate kostar per vCPU och minne per sekund. Det blir ingen stor besparing för en liten sajt, men det kostar mindre tid att sköta.

**Varför inte Lambda för WordPress?** En Lambda-funktion körs bara när något händer, och högst 15 minuter per anrop. WordPress behöver en webbserver som alltid är igång.

### Steg 2: Lambda för små jobb

Om jag har förstått Lambda rätt fungerar den bättre för mindre, avgränsade arbetsuppgifter som inte behöver en server som står igång hela tiden:

| Jobb för Novatrix | Startas av |
|---|---|
| Skicka automatiska e-postmeddelanden | En händelse, t.ex. ett larm via SNS |
| Bearbeta uppladdade filer, t.ex. förminska bilder | En fil hamnar i S3 |
| Schemalagda databasjobb | Ett schema i EventBridge |
| Automatisera enklare administrativa uppgifter, t.ex. en sajtkoll var 5:e minut | Ett schema i EventBridge |

Lambda kostar bara när koden körs, per anrop och körtid. Ett jobb som körs några gånger om dagen kostar nästan ingenting, jämfört med en server som står och väntar.

### Ordningen och varför

1. **Steg 0 är redan gjort:** databas, filer, lösenord, trafik och skalning sköts av AWS.
2. **Steg 1, containers:** ger störst vinst, eftersom webbservrarna är det sista Novatrix sköter själva.
3. **Steg 2, Lambda:** små jobb, ett i taget, när behovet finns.

Ett steg i taget gör att varje ändring kan testas. Larmen och dashboarden från den här veckan visar direkt om något blir sämre efter ett steg.

---

## Delmoment 5: Varför central monitorering är väsentlig

### Varför räcker det inte att logga in med SSH?

Auto Scaling kan automatiskt ersätta en trasig server med en helt ny instans. Då kan man råka undersöka problemet på fel ställe:

- Servern kan försvinna.
- Loggarna kan försvinna.
- Problemet kan finnas på flera servrar.
- SSH visar bara en server.

Det hände på riktigt den här veckan. Instance refreshen bytte ut båda servrarna, men loggarna finns kvar i CloudWatch. Logs Insights visade besöken från **båda** servrarna i samma fråga.

### Vad kan hända utan larm?

- **Långsammare system:** om en server börjar prestera dåligt kan användarna få långa laddningstider.
- **Driftstörningar:** om båda servrarna får problem har lastbalanseraren ingen frisk server att skicka besökarna till.
- **Förlorad information:** om loggarna bara sparas lokalt kan viktig felsökningsinformation försvinna när AWS ersätter servern.

Med larmen får Novatrix ett mail inom några minuter, även mitt i natten, och i mailet står vad man ska göra.

### Varför just CPU, minne, disk och loggning?

| Vad | Varför för Novatrix | Var det mäts |
|---|---|---|
| **CPU** | Styr skalningen. Hög CPU länge = skalningen hinner inte med. | `AWS/EC2`, utan agent |
| **Minne** | En t3.micro har bara 1 GB. Fullt minne = långsam eller kraschad WordPress. | `CWAgent`, syns bara inifrån servern |
| **Disk** | Full disk = Apache kan inte skriva, WordPress kan sluta fungera. | `CWAgent`, syns bara inifrån servern |
| **Loggning** | Visar **vad** som hände: vilka sidor, vilka fel, på vilken server. | CloudWatch Logs |

I en skalbar miljö kommer och går servrarna. Därför måste monitoreringen vara **central** och mäta på **gruppen**, inte på en enskild server.

---

## Problem och lösning

**1. SNS-prenumerationen misslyckades.** Jag fick `InvalidParameter: Email address`. Jag använde `Read-Host` och skrev min e-postadress som **frågetext**. Sedan klistrade jag in nästa kommando som **svar**, så variabeln innehöll ett kommando i stället för en adress. Lösning: jag körde `aws sns subscribe --protocol email` med adressen direkt, en gång, och bekräftade mailet. Lärdom: i `Read-Host "text"` är texten frågan som visas, och svaret skrivs efteråt.

**2. E-postadressen syns i mailen.** Längst ner i varje mail från AWS finns en länk för att avsluta prenumerationen, och i den står adressen. Bilderna på mailen är därför beskurna ovanför länken.

**3. Kontonumret syns i bilder.** Det står i topicets ARN och i `SOURCE`-raden i Log Analytics. Det är maskat som `<konto>`.

---

## Kostnad och städning

**Kostnad.** Monitoreringen ryms i CloudWatch gratisnivå enligt [AWS prissida](https://aws.amazon.com/cloudwatch/pricing/):

| Del | Gratis per månad | Jag använder |
|---|---|---|
| Larm | 10 | 4 egna + 2 från skalningen |
| Egna mätvärden (agenten) | 10 | ca 6 åt gången (minne och disk, för gruppen och per server) |
| Dashboards | 3 | 1 |
| Loggar och Logs Insights | 5 GB | under 1 MB |

Efter gratisnivån kostar ett larm 0,10 USD och ett eget mätvärde 0,30 USD per månad.

**Städning.** Veckans delar rivs så här:

```powershell
aws cloudwatch delete-alarms --alarm-names novatrix-cpu-hog novatrix-minne novatrix-disk novatrix-unhealthy
aws cloudwatch delete-dashboards --dashboard-names novatrix-drift
$topic = aws sns list-topics --query "Topics[?ends_with(TopicArn, ':novatrix-larm')].TopicArn" --output text
aws sns delete-topic --topic-arn $topic
aws logs delete-log-group --log-group-name /novatrix/httpd/access
aws logs delete-log-group --log-group-name /novatrix/httpd/error
aws ssm delete-parameter --name AmazonCloudWatch-novatrix
```

`list-topics` letar upp topicets ARN, så kontonumret behöver inte stå i repot. Prenumerationen försvinner med topicet.

Sedan rivs resten som i V47: Auto Scaling-gruppen först, sedan lastbalanseraren, target groupen, launch templaten och AMI:n med snapshot. Sist tas stackarna bort i omvänd ordning: webb, data, nät.

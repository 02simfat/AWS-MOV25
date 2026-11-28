# AWS - Uppgift 6 (V47)

**Skalbarhet och tillgänglighet**

- **Namn:** Simon Fatty
- **Kurs:** Amazon Web Services, MOV25
- **Repo:** https://github.com/02simfat/AWS-MOV25 (dokumentationen ligger i mappen `V47`)
- **Datum:** 2026-11-28

## Sammanfattning

Novatrix WordPress-sajt körs nu av en **Auto Scaling-grupp** med 2 till 4 servrar i **två zoner**, bakom en **Application Load Balancer**. Besökarna når bara lastbalanseraren, och servrarna nås inte direkt på port 80. Vid last skalade gruppen från 2 till 4 servrar. När jag avslutade en server med flit fick bara 1 förfrågan av 11 fel, och gruppen startade en ersättare själv. Nätet ändrades med kod (`natverk.yaml`), och resten byggdes i konsolen.

## Innehåll

1. Arkitektur
2. Delmoment 1: Repo
3. Delmoment 2: Förbered utrullning (nät, AMI, launch template)
4. Delmoment 3: Auto Scaling
5. Delmoment 4: Load balancing
6. Delmoment 5: Beräkna kostnaden
7. Delmoment 6: Verifiera och dokumentera
8. Problem och lösning
9. Städning

---

## Arkitektur

![Arkitekturskiss för V47](Bilder-v47/28-arkitektur.png)

**En förfrågan genom lösningen:**

1. Besökaren surfar till lastbalanserarens DNS-namn.
2. `novatrix-alb-sg` släpper in port 80.
3. Listenern skickar förfrågan till target groupen `novatrix-web-tg`.
4. Target groupen väljer en **frisk** server, i zon a eller zon b.
5. Servern läser inlägg från `novatrix-db` och filer från `novatrix-efs`.

Servrarna är **stateless**: inget sparas bara på en server. Inlägg ligger i RDS, bilder på EFS och lösenordet i Secrets Manager. Därför kan en server avslutas när som helst utan att något försvinner.

**Byggordning:** nät → AMI → launch template → target group → ALB → peka om WordPress → grupp → ta bort `novatrix-web`.

---

## Delmoment 1: Repo

```
V47/
├── natverk.yaml   ändrad: novatrix-public-b och novatrix-alb-sg
├── data.yaml      oförändrad från V46
├── webb.yaml      ändrad: utan WebServer, bara roll och instance profile
├── Bilder-v47/
└── README.md
```

Jag kopierade templaterna från V46 till V47 innan jag ändrade dem. Då är V46 kvar som den lämnades in, och V47 innehåller allt som behövs för veckans miljö.

```
aedf82b V47: webb.yaml without WebServer, the Auto Scaling group runs the web servers
da14939 V47: natverk.yaml public-b subnet and alb security group
d20f586 V47: copy templates from V46
```

---

## Delmoment 2: Förbered utrullning

### Nätet för två zoner (kod)

En ALB kräver subnät i minst två zoner, men det fanns bara ett publikt subnät. Jag ändrade `natverk.yaml`, inte konsolen:

| Ändring | Varför |
|---|---|
| `PublicSubnetB`: `10.0.3.0/24` i zon b, `MapPublicIpOnLaunch: true` | Andra zonen för ALB:n och servrarna. Publik IP behövs för att nå internet utan en dyr NAT gateway. |
| `PublicSubnetBRoute` | Samma route table, alltså samma väg till internet gateway |
| `PublicSubnetBNacl` | Samma NACL-regler som det första publika subnätet |
| `AlbSecurityGroup` (`novatrix-alb-sg`) | 80 och 443 från alla, till lastbalanseraren |
| `WebSecurityGroup` | Port 80 **bara från `novatrix-alb-sg`**. 443 är borttagen och SSH från min IP är kvar. |
| 2 nya exports | `novatrix-public-b-subnet-id` och `novatrix-alb-sg-id` |

`GroupDescription` på webbgruppen är **inte** ändrad, fast texten inte stämmer längre. En ny beskrivning gör att gruppen måste ersättas, och en grupp med eget namn kan inte ersättas.

```powershell
cd C:\AWS\MOV25-AWS\V47
aws cloudformation validate-template --template-body file://natverk.yaml
aws cloudformation deploy --template-file natverk.yaml --stack-name novatrix-natverk --parameter-overrides MyIp=<min-ip>/32 --no-execute-changeset
$cs = aws cloudformation list-change-sets --stack-name novatrix-natverk --query "Summaries[0].ChangeSetName" --output text
aws cloudformation describe-change-set --stack-name novatrix-natverk --change-set-name $cs --query "Changes[].ResourceChange.[Action,LogicalResourceId,Replacement]" --output table
git add natverk.yaml
git commit -m "V47: natverk.yaml public-b subnet and alb security group"
aws cloudformation execute-change-set --stack-name novatrix-natverk --change-set-name $cs
aws cloudformation wait stack-update-complete --stack-name novatrix-natverk
```

Change setet:

```
| Add    | AlbSecurityGroup   | None  |
| Add    | PublicSubnetBNacl  | None  |
| Add    | PublicSubnetBRoute | None  |
| Add    | PublicSubnetB      | None  |
| Modify | WebSecurityGroup   | False |
```

`Modify ... False` betyder att reglerna ändras på plats. Gruppen behåller sitt id, så databasen och EFS påverkas inte.

![Resource map med fyra subnät](Bilder-v47/03-resource-map-v47.png)

Verifiering:

```
novatrix-web-sg:  80 från sg-0e02382acb2de0f54 (novatrix-alb-sg),  22 från <min-ip>/32
Test-NetConnection <novatrix-web> -Port 80  ->  TcpTestSucceeded : False
ssh till novatrix-web                       ->  fungerar
```

Servern nås inte längre direkt på port 80, och det är väntat. SSH från min IP fungerar fortfarande.

### AMI

**EC2 → Instances → `novatrix-web` → Actions → Image and templates → Create image**, med namnet `novatrix-web-v47` och **Reboot instance** ikryssat. Omstarten gör att alla filer är sparade på disken när kopian tas.

```
aws ec2 describe-images --owners self --filters "Name=name,Values=novatrix-web-v47" --query "Images[].[ImageId,State]" --output table
| ami-0476578b3ae040f26 | available |
```

AMI:n innehåller WordPress, `wp-config.php` och fstab-raden för EFS. Varje ny server blir därför identisk. Eftersom `wp-config.php` innehåller databasens lösenord är AMI:n **privat** och delas inte.

### Launch template

**EC2 → Launch Templates → Create launch template**

| Fält | Värde | Varför |
|---|---|---|
| Namn | `novatrix-web-lt` | |
| AMI | `novatrix-web-v47` | Servern med WordPress |
| Typ och key pair | `t3.micro`, `novatrix-key` | |
| Subnät | **Inte med i templaten** | Gruppen väljer subnät, så att den kan sprida servrarna över två zoner |
| Security group | `novatrix-web-sg` | |
| IAM instance profile | `novatrix-ec2-s3-read` | Annars saknar servrarna rollen |
| Detailed monitoring | På | CPU mäts varje minut, så skalningen reagerar snabbare |
| Tagg | `Name = novatrix-web` på instanser | |

```
aws ec2 describe-launch-template-versions --launch-template-name novatrix-web-lt --versions 1 --query "..." --output table
| AMI        | ami-0476578b3ae040f26                                      |
| Monitoring | True                                                       |
| Nyckel     | novatrix-key                                               |
| Roll       | arn:aws:iam::<konto>:instance-profile/novatrix-ec2-s3-read |
| SG         | sg-09d4048c6b5758227                                       |
| Subnat     | None                                                       |
| Typ        | t3.micro                                                   |
```

---

## Delmoment 3: Auto Scaling

**EC2 → Auto Scaling Groups → Create Auto Scaling group**

| Inställning | Värde | Varför |
|---|---|---|
| Namn och template | `novatrix-web-asg`, `novatrix-web-lt` (Default) | |
| Subnät | `novatrix-public` och `novatrix-public-b` | En server i varje zon |
| Load balancing | Target group `novatrix-web-tg` | Nya servrar registreras automatiskt |
| Health checks | **ELB** på, grace period **300 s** | Servrar som lever men inte svarar byts också ut. 300 s ger tid att starta. |
| Min / desired / max | **2 / 2 / 4** | Min 2 ger en reserv om en zon faller. Max 4 är taket för kostnaden. |
| Scaling policy | `novatrix-cpu-50`: target tracking, **Average CPU 50 %**, warmup 300 s | 50 % ger marginal medan nya servrar startar |

```
aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names novatrix-web-asg --query "AutoScalingGroups[0].Instances[].[InstanceId,AvailabilityZone,HealthStatus,LifecycleState]" --output table
| i-07100a66c6d894fd4 | eu-north-1b | Healthy | InService |
| i-083e31529206d2e7d | eu-north-1a | Healthy | InService |
```

![Auto Scaling-gruppen med två friska servrar](Bilder-v47/14-asg.png)

### novatrix-web togs bort med kod

När gruppen fungerade behövdes inte den gamla servern. Jag tog bort `WebServer` ur `webb.yaml`. Rollen och instance profile ligger kvar, eftersom launch templaten använder dem.

```
aws cloudformation deploy --template-file webb.yaml --stack-name novatrix-webb --capabilities CAPABILITY_NAMED_IAM --parameter-overrides DataBucket=novatrix-bucket-01 BackupBucket=novatrix-backup-bucket --no-execute-changeset
| Remove | WebServer | None |
```

```
| i-06ce4e8cd0e01ed7d | eu-north-1a | terminated |   gamla novatrix-web
| i-083e31529206d2e7d | eu-north-1a | running    |   gruppen
| i-07100a66c6d894fd4 | eu-north-1b | running    |   gruppen
curl.exe -s -o NUL -w "%{http_code}\n" http://novatrix-alb-299952537.eu-north-1.elb.amazonaws.com/
200
```

---

## Delmoment 4: Load balancing

### Target group

`novatrix-web-tg`: Instances, HTTP 80, `novatrix-vpc`, health check `/wp-login.php`, success code `200`. Inga mål registrerades för hand, eftersom gruppen gör det.

`/wp-login.php` svarar 200 bara när **PHP och databasen** fungerar. `/` kan svara med en omdirigering (302), som räknas som fel.

### Lastbalanseraren

`novatrix-alb`: Internet-facing, IPv4, `novatrix-vpc`, zon a → `novatrix-public`, zon b → `novatrix-public-b`, **bara** `novatrix-alb-sg`, och listenern **HTTP 80 → `novatrix-web-tg`**.

```
aws elbv2 describe-load-balancers --names novatrix-alb --query "LoadBalancers[0].[State.Code,DNSName]" --output table
| active                                               |
| novatrix-alb-299952537.eu-north-1.elb.amazonaws.com |
```

![novatrix-alb med två zoner och listener](Bilder-v47/10-alb.png)

### Peka om WordPress till lastbalanseraren

WordPress sparar sin adress i databasen (`siteurl` och `home`). Där stod den gamla serverns IP, så WordPress hade skickat besökarna förbi lastbalanseraren. På servern:

```bash
DB_HOST=$(grep DB_HOST /var/www/html/wp-config.php | cut -d"'" -f4)
DB_PASS=$(grep DB_PASSWORD /var/www/html/wp-config.php | cut -d"'" -f4)
mysql -h "$DB_HOST" -u admin -p"$DB_PASS" wordpress -e "UPDATE wp_options SET option_value='http://novatrix-alb-299952537.eu-north-1.elb.amazonaws.com' WHERE option_name IN ('siteurl','home');"
mysql -h "$DB_HOST" -u admin -p"$DB_PASS" wordpress -e "UPDATE wp_posts SET post_content = REPLACE(post_content, 'http://<gamla-ip>', 'http://novatrix-alb-299952537.eu-north-1.elb.amazonaws.com');"
```

- Endpoint och lösenord läses från `wp-config.php` till variabler, så de syns aldrig.
- Den andra `UPDATE` rättar bildadressen i mitt V46-inlägg, som hade den gamla IP:n inbakad.

```
| home    | http://novatrix-alb-299952537.eu-north-1.elb.amazonaws.com |
| siteurl | http://novatrix-alb-299952537.eu-north-1.elb.amazonaws.com |
```

![WordPress via lastbalanseraren](Bilder-v47/16-sajten-via-alb.png)

---

## Delmoment 5: Beräkna kostnaden

Beräknat med **AWS Pricing Calculator**: [min kalkyl](https://calculator.aws/#/estimate?id=7e2bb772bf77cb5e82f9481ae0c60a4a4db38dbf)

### Två summor

| Läge | Servrar | Per månad | Per år |
|---|---|---|---|
| **Normal last** | 2 (min) | **104,68 USD** | 1 256 USD |
| **Utskalat** | 4 (max) | **135,05 USD** | 1 621 USD |
| Skillnad | +2 | **+30,37 USD** | |

"Utskalat" räknar med att gruppen står på **max 4 servrar hela månaden**. Det är det värsta som kan hända, och max 4 är taket för kostnaden.

### Per tjänst (USD per månad)

| Tjänst | Normal | Utskalat | Kommentar |
|---|---|---|---|
| Amazon RDS (MariaDB) | 57,88 | 57,88 | db.t3.micro, Single-AZ, 20 GB gp2 |
| Application Load Balancer | 23,03 | 23,03 | Kostar per timme, även när ingen surfar |
| Amazon EC2 | 15,77 | 31,54 | t3.micro, 2 respektive 4 servrar |
| Public IPv4 | 7,30 | 21,90 | 0,005 USD per adress och timme |
| AWS Secrets Manager | 0,40 | 0,40 | 1 hemlighet |
| Amazon EFS | 0,30 | 0,30 | 1 GB |
| **Summa** | **104,68** | **135,05** | |

### Dyraste delarna

1. **Databasen (RDS), ca 55 % vid normal last.** Den går dygnet runt och skalar inte med trafiken.
2. **Lastbalanseraren, ca 22 %.** En fast kostnad per timme, oavsett trafik.
3. **Servrarna (EC2) och deras IPv4-adresser.** Det är bara de som ökar när gruppen skalar ut. Varje extra server kostar ca 7,9 USD/mån för instansen plus 3,65 USD/mån för sin publika IP.

### Antaganden

- Region **Europe (Stockholm)**, **On-Demand**, **730 timmar** per månad (dygnet runt).
- **Låg trafik.** ALB:n räknas med kalkylatorns standard för trafik, och dataöverföring ut till internet är inte med.
- **Databasen är Single-AZ.** Multi-AZ hade ungefär **fördubblat** RDS-kostnaden (ca +58 USD/mån), men databasen hade då klarat att en zon faller. Det är ett medvetet val för en liten sajt.
- **Lagring:** EFS räknas som 1 GB. Den faktiska användningen är bara ca 16 MB.
- **Public IPv4:** Vid normal last räknade jag servrarnas 2 adresser. Utskalat räknade jag 6 adresser (4 servrar och lastbalanserarens 2). Med ALB:ns 2 adresser även vid normal last blir normal last ca **112 USD/mån** (+7,30).

### Inte med i beräkningen

- Diskarna på servrarna (EBS), snapshoten under AMI:n och backuperna i S3. Det är några få USD.
- Detailed monitoring och CloudWatch-larmen.
- Extra CPU-krediter för `t3` vid långvarig hög last.
- Dataöverföring ut till internet, och moms.

### Slutsats

Att gå från 2 till 4 servrar kostar ca **30 USD/mån mer**. Det är billigt jämfört med att sajten går ner vid en topp. Den största fasta kostnaden är databasen och lastbalanseraren, och de kostar lika mycket oavsett trafik. Därför rivs miljön när den inte används.

---

## Delmoment 6: Verifiera och dokumentera

### Skalning ut vid last

På båda servrarna startade jag två processer som tar en hel CPU-kärna var (`t3.micro` har 2 kärnor). `timeout 900` stoppar dem automatiskt efter 15 minuter.

```bash
nohup timeout 900 yes > /dev/null 2>&1 &
nohup timeout 900 yes > /dev/null 2>&1 &
```

Sedan följde jag larmen och gruppens aktiviteter från min dator:

```powershell
aws cloudwatch describe-alarms --alarm-name-prefix TargetTracking-novatrix-web-asg --query "MetricAlarms[].[AlarmName,StateValue]" --output table
aws autoscaling describe-scaling-activities --auto-scaling-group-name novatrix-web-asg --max-items 4 --query "Activities[].[StartTime,StatusCode,Description]" --output table
```

```
| TargetTracking-novatrix-web-asg-AlarmHigh-... | ALARM |
| TargetTracking-novatrix-web-asg-AlarmLow-...  | OK    |

| 2026-11-28T10:42:17Z | Successful | Launching a new EC2 instance: i-03f70495e2407d48b |
| 2026-11-28T10:42:17Z | Successful | Launching a new EC2 instance: i-0d533f763abc3e7c3 |
```

Cause:

```
At 2026-11-28T10:42:03Z a monitor alarm TargetTracking-novatrix-web-asg-AlarmHigh-... in state ALARM
triggered policy novatrix-cpu-50 changing the desired capacity from 2 to 4.
```

```
| i-03f70495e2407d48b | healthy |
| i-083e31529206d2e7d | healthy |
| i-0d533f763abc3e7c3 | healthy |
| i-07100a66c6d894fd4 | healthy |
```

| Tid (svensk tid) | Vad hände |
|---|---|
| 11:32 | Lasten startade, ca 80–90 % CPU per process |
| 11:42 | `AlarmHigh` → ALARM, desired 2 → 4, två nya servrar startade |
| ca 11:47 | Alla 4 servrar var healthy, och lasten stoppades av `timeout` |

Gruppen gick direkt till max 4. Två servrar på nästan 100 % behöver ungefär fyra servrar för att snittet ska bli 50 %.

![Gruppen utskalad till 4 servrar](Bilder-v47/21-utskalat-4.png)

### Skalning in när lasten försvann

```
| 2026-11-28T11:08:30Z | Successful | Terminating EC2 instance: i-07100a66c6d894fd4 |
| 2026-11-28T11:03:19Z | Successful | Terminating EC2 instance: i-083e31529206d2e7d |

At 2026-11-28T11:03:09Z a monitor alarm TargetTracking-novatrix-web-asg-AlarmLow-... in state ALARM
triggered policy novatrix-cpu-50 changing the desired capacity from 4 to 3.
```

Inskalningen gick långsammare (ca 15 minuter) och en server i taget, 4 → 3 → 2. Varje server fick först avsluta pågående besök (**connection draining**) innan den stängdes av.

### Bortfall av en server (failover)

En "vakt" i en terminal frågade sajten varannan sekund. I en annan terminal avslutade jag en av gruppens servrar:

```powershell
while ($true) { "{0}  {1}" -f (Get-Date -Format "HH:mm:ss"), (curl.exe -s -o NUL -m 5 -w "%{http_code}" http://novatrix-alb-299952537.eu-north-1.elb.amazonaws.com/); Start-Sleep 2 }
```

```powershell
$server = aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names novatrix-web-asg --query "AutoScalingGroups[0].Instances[0].InstanceId" --output text
aws ec2 terminate-instances --instance-ids $server --query "TerminatingInstances[].[InstanceId,CurrentState.Name]" --output table
| i-03f70495e2407d48b | shutting-down |
```

Vaktens rader:

```
12:26:09  200
12:26:11  200
12:26:13  200
12:26:16  200
12:26:18  502   <- servern försvann
12:26:20  200
```

Gruppens aktiviteter och läget efteråt:

```
| 2026-11-28T11:28:04Z | Successful | Launching a new EC2 instance: i-054095c055cf303da |
| 2026-11-28T11:28:02Z | Successful | Terminating EC2 instance: i-03f70495e2407d48b     |

| i-054095c055cf303da | eu-north-1b | Healthy | InService |
| i-0d533f763abc3e7c3 | eu-north-1a | Healthy | InService |
```

| Tid (svensk tid) | Vad hände |
|---|---|
| 12:26:17 | Jag avslutade `i-03f7…` i zon b |
| 12:26:18 | **1 förfrågan av 11 fick 502**, alla andra fick 200 |
| 12:28:02 | Gruppen upptäckte att servern var borta |
| 12:28:04 | Ersättaren `i-0540…` startade, i **samma zon** (b) så att gruppen blev balanserad igen |
| 12:34 | Två servrar healthy igen. Ingen människa gjorde något (**self-healing**). |

`502` betyder att lastbalanseraren skickade en förfrågan till servern precis när den stängdes av. Direkt efter slutade den skicka dit.

![Vakten under failover](Bilder-v47/26-failover-curl.png)

### Hur lösningen svarar på last och fel

| Händelse | Vad händer |
|---|---|
| **Last** | CPU över 50 % → `AlarmHigh` → desired höjs → nya servrar startar och får trafik när de är healthy (ca 5–10 min) |
| **Lugn** | CPU under målet en längre stund → `AlarmLow` → en server i taget tas bort efter draining |
| **En server går sönder** | Health checken eller EC2 märker det → servern tas ur trafik → gruppen startar en ersättare |
| **En zon faller** | Servern i den andra zonen tar all trafik, och ersättare startas där. Databasen är Single-AZ och är därför en **medveten felpunkt**: Multi-AZ hade kostat mer. |

---

## Problem och lösning

**1. Gruppen skalade inte.** `describe-alarms` gav inget svar alls. Under **Automatic scaling** stod det *Dynamic scaling policies (0)*: ingen policy hade valts när gruppen skapades, och utan policy finns inga larm. Lösning: jag skapade `novatrix-cpu-50` (target tracking, CPU 50 %). Inom några minuter gick `AlarmHigh` till ALARM och gruppen skalade ut.


---

## Städning

Det som klickades fram rivs i den här ordningen. **Gruppen först**, annars startar den nya servrar:

1. Auto Scaling-gruppen `novatrix-web-asg` (Delete)
2. Lastbalanseraren `novatrix-alb`
3. Target groupen `novatrix-web-tg`
4. Launch templaten `novatrix-web-lt`
5. AMI:n `novatrix-web-v47` (Deregister) och snapshoten under den (Delete). En snapshot kostar tills den tas bort.

Stackarna rivs sedan med `delete-stack` i omvänd ordning: webb, data, nät.

AMI:n fungerar bara med den nuvarande databasen och EFS. Efter en ny datastack pekar `wp-config.php` och fstab i AMI:n på resurser som inte finns längre, och då måste en ny AMI göras.

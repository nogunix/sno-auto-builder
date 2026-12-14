# AWS (ブランク環境) での実機検証メモ

- 対象: `00-aws-host.yml` / `99-aws-destroy-host.yml` による AWS 上のラボホスト構築と、その上での既存フロー (01 → 02 → 03) の完走
- 実施日: 2026-12-12 (compact / disconnected は 2026-12-13)
- 環境: RHDP の AWS Blank Open Environment (何も作られていないアカウント)、リージョン ap-northeast-1、`m8i.4xlarge` (16 vCPU / 64 GiB、ネスト仮想化有効)、gp3 300 GB。ワークステーションは macOS (Apple Silicon)、OpenTofu 1.13.11、AWS provider 6.75.0
- 版: OCP **5.0.4** (`sno_cluster_version: stable`)、ホスト OS CentOS Stream 10 (AMI `CentOS Stream 10 x86_64 20261207`)
- ブランチ: `feat/aws-host` (main から分岐)
- 構成: EC2 インスタンス 1 台を libvirt ホストとし、その上に従来どおり bastion VM と SNO master VM を作る。01〜99 は無改修でインスタンス上の `localhost` として動く

> 表記: **【実機確認】** = 本検証で実際に実行して確認したもの。**【未実施】** = 実行していないもの。

---

## 1. 結果一覧

| 項目 | 実行 | 結果 | 注意点 / 気付き |
|---|---|---|---|
| ブランクアカウントでの VPC / サブネット / IGW / SG / キーペア / EC2 / EIP 作成 | 実機確認 | `00` 全体 2 分 49 秒 (うち `tofu apply` 25 秒、パッケージ導入 82 秒) | 機種を提供している AZ は `aws_ec2_instance_type_offerings` で自動選択。ap-northeast-1 で m8i.4xlarge は利用可能だった |
| ネスト仮想化 | 実機確認 | `/dev/kvm` あり、`kvm_intel` ロード、x86-64-v3/v4 supported | 機種が対応していても `cpu_options.nested_virtualization = "enabled"` が必要 (既定は無効) |
| `99-aws-destroy-host.yml` | 実機確認 | `tofu destroy` 後に `tofu state list` が空であることを確認してから `~/sno-aws` を削除 | — |
| 01 (bastion + Agent ISO) | 実機確認 | 成功。ISO 生成 45 秒 | 修正 3〜8 (§3) が必要だった |
| 02 (SNO インストール) | 実機確認 | 44 分 15 秒 (bootstrap 12.0 分、install-complete 32.1 分、リトライなし) | 物理ホスト (60 GB / 8 コア) の参考値 約 35 分よりやや遅い程度 |
| 03 (コンソール公開) | 実機確認 | 9 秒 | — |
| ワークステーションからの到達性 (EIP 経由、SG は自分の /32 のみ) | 実機確認 | console 443 → 200、oauth → 403 (ルートパスの正常応答)、80 → 302、API 6443 `/version` → v1.36.6、`oc get nodes,clusterversion` OK | `/etc/hosts` を書かずに `curl --resolve` / `oc --server=https://<EIP>:6443 --tls-server-name=api...` で確認 |
| `00` の再実行 (冪等性) | 実機確認 | 成功。変化はリポジトリの再転送と kubeconfig 取得のみ | `tofu init` は毎回 changed になる (01 と同じ判定方法) |
| compact (3 マスター) on AWS | 実機確認 (2026-12-13) | r8i.4xlarge (16 vCPU / 128 GiB)、gp3 500 GB。01 4 分 12 秒、02 38 分 46 秒 (bootstrap 22.1 分、install-complete 16.6 分、リトライなし)、03 11 秒。3 マスターすべて Ready、ClusterVersion 5.0.4 Available、劣化した ClusterOperator なし。ワークステーションから console 200、`oc get nodes` で 3 台 Ready | `sno_aws_run_extra_vars: {"sno_topology": "compact"}` で指定 (§2)。KSM は無効 (run=0) のままでホストのメモリ使用は 52 GiB / 123 GiB。128 GiB 機なら KSM は不要 |
| disconnected on AWS | 実機確認 (2026-12-13) | compact と同じインスタンスで `99-destroy-all.yml` 後に実行。OCP 5.0.1 (`sno_cluster_version` = `sno_mirror_max_version`)。01 18 分 26 秒 (うちリリースのミラー 14.0 分)、02 38 分 15 秒 (bootstrap 10.5 分、install-complete 27.6 分、リトライなし)、03 9 秒。ClusterVersion 5.0.1 Available、ワークステーションから console 200 | `sno_aws_run_extra_vars: {"sno_disconnected": true, "sno_cluster_version": "5.0.1", "sno_bastion_disk_size": 120}`。ノードから `https://quay.io/v2/` は到達不可 (isolated ネットワーク、`<forward>` なし)、`registries.conf` はミラーを参照、既定 ClusterCatalog 3 つは `Unavailable`、OperatorHub の既定ソース無効、Samples は `Removed`。ホストのディスク使用はミラー込みで 66 GB なので、500 GB は余裕がある (300 GB でも足りる) |

---

## 2. 実行したコマンド (要点)

```sh
# ワークステーション (認証はプロファイル推奨。検証時は環境変数で渡した)
ansible-playbook 00-aws-host.yml \
  -e sno_pull_secret_path=$HOME/openshift-pull-secret/pull-secret.txt \
  -e '{"sno_aws_run_playbooks": ["01-infra-bastion.yml", "02-create-sno-cluster.yml", "03-expose-console.yml"]}'

# 到達性確認 (/etc/hosts を変えずに)
curl -sk --resolve console-openshift-console.apps.ocp4.example.com:443:<EIP> https://console-openshift-console.apps.ocp4.example.com/
oc --kubeconfig ~/sno-aws/kubeconfig --server=https://<EIP>:6443 --tls-server-name=api.ocp4.example.com get nodes

ansible-playbook 99-aws-destroy-host.yml

# compact / disconnected: インスタンス上の 01-03 に渡す変数は sno_aws_run_extra_vars で
# (コマンドラインの -e はワークステーション側の 00 にしか効かない)
ansible-playbook 00-aws-host.yml \
  -e sno_pull_secret_path=$HOME/openshift-pull-secret/pull-secret.txt \
  -e sno_aws_instance_type=r8i.4xlarge -e sno_aws_root_volume_size=500 \
  -e '{"sno_aws_run_playbooks": ["01-infra-bastion.yml", "02-create-sno-cluster.yml", "03-expose-console.yml"],
       "sno_aws_run_extra_vars": {"sno_topology": "compact"}}'
```

---

## 3. 検証で見つけた・直した問題

8 回の試行で次を修正した。**3・5・6・7 は AWS 固有ではなく、まっさらなホストなら必ず踏む前提条件の漏れ**で、これまでの物理ホストではたまたま揃っていたために表に出なかった。

| # | 症状 | 原因 | 修正 |
|---|---|---|---|
| 1 | コレクションが `does not support Ansible version 2.14.18` | CentOS Stream 9 の ansible-core は 2.14、`ansible.posix` / `kubernetes.core` は 2.16 以上を要求 | 既定 AMI を CentOS Stream 10 に変更 (ansible-core 2.16.20)。`00` でバージョンを assert |
| 2 | `00` の再実行で `cloud-init status --wait` が `PermissionError: /run/cloud-init/cloud.cfg` | CS10 では cloud-init 完了後このファイルが root のみ読み取り可 | `become: true` |
| 3 | 01 の `tofu apply` が `dial unix /var/run/libvirt/libvirt-sock: no such file or directory` | dmacvicar/libvirt provider はこのソケットに直接接続する。モジュラーデーモン構成では `virtproxyd.socket` が提供するが、dnf 導入直後は enabled でも未起動。`virsh` は `virtqemud-sock` を使うので気付けない | `00` で各 `virt*d.socket` を (proxy 含め) 起動し、ソケットの存在を assert。README の libvirt 手順にも追記 |
| 4 | 01 が失敗しても 02 / 03 が続けて実行された | タスクの loop は 1 件の失敗では止まらない | 1 つのシェルで順に実行し、最初の失敗で停止 |
| 5 | `exec: "mkisofs": executable file not found in $PATH` | libvirt provider は bastion の cloud-init ISO 作成に `mkisofs` を exec する | `xorriso` を導入。README の Fedora / RHEL / Ubuntu 手順にも追加 |
| 6 | `Cannot access storage file ... (as uid:107, gid:107): Permission denied` | EC2 ログインユーザーのホームが 0700 で、qemu が `~/sno-lab/pool` に到達できない | qemu ユーザーにホームの通過権限 (x) のみを ACL で付与 (`acl` パッケージも導入) |
| 7 | `agent create image` が `exec: "oc": executable file not found in $PATH` | ISO 生成時に `oc image extract` を呼ぶが、01 はホストに `openshift-install` しか置いていなかった | **01 を修正**: 同じリリースの `openshift-client-linux.tar.gz` から `oc` を `sno_tf_dir` に展開し、ISO 生成ステップの PATH 先頭に追加 (`sno_client_url`) |
| 8 | ISO 生成の 14 分後に quay.io から `unauthorized` | 既定パスの pull secret が CI 用ダミー (`fake.example.com` のみ) に置き換わっていた | `00` の冒頭で quay.io と registry.redhat.io の認証の有無を assert (課金前に停止) |
| — | 取得した kubeconfig が 0640 | `fetch` は `mode` を受け付けない | 取得後に `file` で 0600 |

### 既存フロー側で気付いたが今回は直していないもの

- **01 の途中失敗後の再実行**: bastion ドメインの定義後に起動で失敗すると、ドメインは libvirt に残るが tofu state には入らず、次の apply が `domain 'sno01_bastion0' already exists` で失敗する。`99-destroy-all.yml` で掃除してから再実行すれば回復する。02 には master 用の同種の対策 (`virsh destroy` / `undefine`) があるが、01 の bastion にはない。→ **後続の PR で修正済み** (state に無い bastion ドメインだけを 01 が削除する)

---

## 4. 所要時間の記録

| 段階 | 時間 |
|---|---|
| `00` (新規インスタンス、ブートストラップまで) | 2 分 49 秒 |
| 01 (bastion 作成 + 設定 + ISO) | 約 4〜5 分 (試行をまたいで計測。bastion 部分 約 3.5 分 + ISO 45 秒) |
| 02 | 44 分 15 秒 |
| 03 | 9 秒 |
| `99-aws-destroy-host.yml` | 1 分未満 |
| compact (r8i.4xlarge): 01 / 02 / 03 | 4 分 12 秒 / 38 分 46 秒 / 11 秒 |
| disconnected SNO (r8i.4xlarge): 01 / 02 / 03 | 18 分 26 秒 (ミラー 14.0 分) / 38 分 15 秒 / 9 秒 |

---

## 5. 費用・セキュリティ上の注意

- インスタンス、EBS 300 GB、EIP は存在する間課金される。使い終えたら `99-aws-destroy-host.yml`。
- SG は既定でワークステーションのグローバル IP の /32 のみ。`0.0.0.0/0` にはしない。
- AWS の認証情報はワークステーションでのみ使い、インスタンスには渡さない (インスタンスに AWS 権限は不要)。

---

## 6. 第 2 ラウンド: 運用系・06・07・05 (2026-12-13)

- 同じ `r8i.4xlarge` (16 vCPU / 128 GiB、gp3 500 GB) を 1 台作り、シナリオごとに `99-destroy-all.yml` で片付けて使い回した
- シナリオ 1 は `00` 経由 (`sno_aws_run_extra_vars` に RHOAI 用の変数)、修正後の再実行とシナリオ 2・3 はインスタンス上で直接 `ansible-playbook` (00 の経路は 1 で確認済みのため)
- ホストの ansible-core は **2.16.20** (CentOS Stream 10)。CI とモックは 2.20 系なので、版の違いに由来する問題はモックでは出ない (下表 #5)

### 6.1 結果

| シナリオ | 内容 | 結果 |
|---|---|---|
| 1 | SNO 4.20.42 + RHOAI (`sno_master_vcpu: 14`, `sno_master_memory: 48`, LVMS ディスク 100 GB): 01 → 02 → 03 → 04 → 07、`test-console.sh`、`00` の再実行 | 01 6 分 55 秒 / 02 40 分 45 秒 (bootstrap 16.1 分、install-complete 24.6 分) / 03 13 秒 / 07 5 分 15 秒。test-console 12/12。04 は MCP 経由で `prometheus_query` (up のターゲット 68) と `alertmanager_alerts` (Watchdog) が応答。07 は RHOAI 3.4.6 / DSC Ready、ダッシュボードは OAuth へ 302。07 の 2 回目も成功。`00` の再実行はインスタンスを再利用し、RHOAI のパスワードはログに 0 件 |
| 2 | compact (OCP 5.0.x) + 06 で worker 1 台 (`sno_worker_approve_csrs: true`): 99 → 01 → 02 → 03 → 06、`test-console.sh` | 01 3 分 45 秒 / 02 35 分 46 秒 (bootstrap 23.1 分、install-complete 12.6 分) / 03 9 秒 / 06 5 分 7 秒。master ×3 + worker0 が Ready、test-console 15/15 |
| 3 | 05 baremetal day2 (4.20.42 disconnected、`sno_master_layout: baremetal`、`kubernetes-nmstate-operator` の `stable` チャネルのみミラー): 99 → 01 → 02 → 05 | 01 18 分 45 秒 (ミラー込み) / 02 38 分 46 秒。05 は修正後に成功 (2 回目も成功、14 秒)。NMState 4.20.0 Succeeded、NNCP `master0-storage-mgmt` Available、ノードからストレージ NIC (ens5) 経由で bastion の iSCSI LUN にログインし `sdd 5G iscsi LIO-ORG lun0` を確認。ClusterVersion 4.20.42、劣化した ClusterOperator なし。最後に `99-aws-destroy-host.yml` (state が空であることを assert してから `~/sno-aws` を削除) |

### 6.2 見つけて直した問題

| # | 症状 | 原因 | 修正 |
|---|---|---|---|
| 1 | 04 の `podman kube play` が `unauthorized` | 既定イメージ (Konflux の `quay.io/redhat-user-workloads/...openshift-mcp-server`) が匿名 pull を受け付けなくなった。キャッシュの無い新しいホストで初めて表面化 | 既定を Red Hat ビルド `registry.redhat.io/openshift-mcp-beta/openshift-mcp-server-rhel9:0.2` (solution 7145023) に変更し、`--authfile` に pull secret を渡す |
| 2 | 04 の `/healthz` が Connection refused のまま | 0.2 は監視用 toolset の名前が `observability` で、`metrics` を指定すると `invalid toolset name: metrics` で終了を繰り返す。新しい upstream ビルドは逆に `observability` を拒否する | テンプレートが `sno_mcp_toolsets` にある名前に応じて `[toolset_configs.observability]` (`monitoring_namespace` のみ。ルートは API から自動で見つける) か `[toolset_configs.metrics]` を出すように変更。既定は `observability`。test-render で両方を assert |
| 3 | 07 が `No such file or directory: b'oc'` | 07 は PATH 上の `oc` を前提にしていたが、新しいホストでは 01 が置いた `sno_tf_dir/oc` しかない | 07 の全 play で `sno_tf_dir` を PATH の先頭に追加 |
| 4 | 07 が `no matches for kind "DataScienceCluster" in version ".../v2"` | 4.20 のカタログでは `stable` チャネルが RHOAI **2.25** を指しており、2.x は v2 の DSC を提供しない | `sno_rhoai_channel` の既定を `stable-3.4` に変更。CSV 導入後に CRD が v2 を提供しているか assert (2.x は 3.x へその場で上げられないので、メッセージで削除手順を案内)。モックにネガティブテストを追加 |
| 5 | 07 の 2 回目でバケット作成 Job が `bucket rhoai already exists` で CrashLoop → タイムアウト | テンプレートのコメントは「既存バケットの作成は無害」としていたが、seaweedfs 4.55 の `s3.bucket.create` は失敗を返す | 一覧に無いときだけ作成するように変更 |
| 6 | 06 の CSR 承認タスクが `expected token 'end of print statement', got 'not'` | ガイドの go-template (`{{range .items}}{{if not .status}}…`) を `{% raw %}` で囲んで `environment` に渡していたが、ansible-core **2.16** はこれをもう一度テンプレート処理する (2.20 では起きない) | `oc get csr --no-headers \| awk '$NF == "Pending"'` で選ぶ方式に変更。モックの `oc` が承認済みと Pending を 1 件ずつ返し、Pending だけ承認されることを mock-run で確認 |
| 7 | 05 の iSCSI 確認 (`oc debug node`) が 15 分でタイムアウト | `oc debug node` の既定イメージ `registry.redhat.io/rhel9/support-tools` はミラーに無く、disconnected ではデバッグ Pod が `ImagePullBackOff` のまま | `openshift/tools` ImageStream が digest で指すリリース同梱の tools イメージを `--image` に渡す (リリースの IDMS でミラーに解決される)。mock-run で `--image` を assert |
| 8 | 7 の修正直後、`unrecognized identifier latest` | `command` モジュールの引数分割で jsonpath の `"latest"` の引用符が消えた | jsonpath 全体を単引用符で囲む。モックの `oc` も引用符の無いフィルタを拒否するようにした |
| — | `00` の失敗時出力に RHOAI のパスワードが出た | `sno_aws_run_extra_vars` をコマンドラインの JSON として埋め込んでいたため、失敗時の `cmd` に出る | インスタンス上に 0600 のファイルとして書き (`no_log`)、`-e @file` で渡す。サマリにはキー名だけを出す |
| — | 07 が新しいホストで htpasswd を作れない | 07 は `htpasswd` を前提にしているが何もインストールしない | `00` のパッケージに `httpd-tools` を追加 |

### 6.3 気付いたが直していないもの

- 07 の 2 回目でも `changed=11` になる。`oc apply` 系のタスクは `changed_when: true` なので設計どおりだが、冪等性をログで確認したい場合は紛らわしい。
- `test/test-console.sh` は kubeadmin パスワードを `[OK]` 行として出力する (CLAUDE.md に記載済み)。`grep OK` などでの抜き出しでもパスワードが混ざるので注意。
- 06 の再実行 (同じ設定) はノード ISO を作り直さず 4 秒で終わった (モックと同じ挙動を実機でも確認)。
- 2.25 を誤って入れた後に 3.4 へ入れ直すには、Subscription / CSV / DSCInitialization を削除する必要がある。Operator を先に消すと DSCInitialization のファイナライザが残るので、手で外した。

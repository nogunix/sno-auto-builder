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

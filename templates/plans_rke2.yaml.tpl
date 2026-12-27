# Server plan
apiVersion: upgrade.cattle.io/v1
kind: Plan
metadata:
  name: server-plan
  namespace: system-upgrade
  labels:
    rke2_upgrade: server
spec:
  concurrency: 1
  %{~ if version == "" ~}
  channel: https://update.rke2.io/v1-release/channels/${channel}
  %{~ else ~}
  version: ${version}
  %{~ endif ~}
  nodeSelector:
    matchExpressions:
        - {key: rke2_upgrade, operator: Exists}
        - {key: rke2_upgrade, operator: NotIn, values: ["disabled", "false"]}
        - {key: node-role.kubernetes.io/control-plane, operator: In, values: ["true"]}
        - {key: kured, operator: NotIn, values: ["rebooting"]}
  tolerations:
    - {key: node-role.kubernetes.io/control-plane, effect: NoSchedule, operator: Exists}
    - {key: CriticalAddonsOnly, effect: NoExecute, operator: Exists}
  serviceAccountName: system-upgrade
  cordon: true
  %{~ if upgrade_window != null ~}
  window:
    days:
      %{~ for day in length(upgrade_window.days) > 0 ? upgrade_window.days : ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"] ~}
      - ${jsonencode(day)}
      %{~ endfor ~}
    startTime: ${jsonencode(coalesce(upgrade_window.startTime, "00:00"))}
    endTime: ${jsonencode(coalesce(upgrade_window.endTime, "23:59:59"))}
    %{~ if upgrade_window.timeZone != "" ~}
    timeZone: ${jsonencode(upgrade_window.timeZone)}
    %{~ endif ~}
  %{~ endif ~}
  upgrade:
    image: rancher/rke2-upgrade
---
# Agent plan
apiVersion: upgrade.cattle.io/v1
kind: Plan
metadata:
  name: agent-plan
  namespace: system-upgrade
  labels:
    rke2_upgrade: agent
spec:
  concurrency: 1
  %{~ if version == "" ~}
  channel: https://update.rke2.io/v1-release/channels/${channel}
  %{~ else ~}
  version: ${version}
  %{~ endif ~}
  nodeSelector:
    matchExpressions:
      - {key: kubernetes.io/os, operator: In, values: ["linux"]}
      - {key: node-role.kubernetes.io/control-plane, operator: NotIn, values: ["true"]}
      # Optionally limit the upgrade to nodes that have an "rke2-upgrade" label, and
      # exclude nodes where the label value is "disabled" or "false". To upgrade all
      # agent nodes, remove the following two items.
      - {key: rke2_upgrade, operator: Exists}
      - {key: rke2_upgrade, operator: NotIn, values: ["disabled", "false"]}
      - {key: node-role.kubernetes.io/control-plane, operator: NotIn, values: ["true"]}
      - {key: kured, operator: NotIn, values: ["rebooting"]}
  prepare:
    args:
    - prepare
    - server-plan
    image: rancher/rke2-upgrade
  serviceAccountName: system-upgrade
  %{ if drain }drain:
   force: true
   disableEviction: ${disable_eviction}
   skipWaitForDeleteTimeout: 60%{ endif }
  %{ if !drain }cordon: true%{ endif }
  %{~ if upgrade_window != null ~}
  window:
    days:
      %{~ for day in length(upgrade_window.days) > 0 ? upgrade_window.days : ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday"] ~}
      - ${jsonencode(day)}
      %{~ endfor ~}
    startTime: ${jsonencode(coalesce(upgrade_window.startTime, "00:00"))}
    endTime: ${jsonencode(coalesce(upgrade_window.endTime, "23:59:59"))}
    %{~ if upgrade_window.timeZone != "" ~}
    timeZone: ${jsonencode(upgrade_window.timeZone)}
    %{~ endif ~}
  %{~ endif ~}
  upgrade:
    image: rancher/rke2-upgrade

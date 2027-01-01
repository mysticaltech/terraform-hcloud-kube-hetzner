---
apiVersion: v1
kind: Namespace
metadata:
  name: ${longhorn_namespace}
---
apiVersion: helm.cattle.io/v1
kind: HelmChart
metadata:
  name: longhorn
  namespace: kube-system
spec:
  chart: longhorn
  repo: ${longhorn_repository}
  version: "${version}"
  targetNamespace: ${longhorn_namespace}
  bootstrap: ${bootstrap}
  valuesContent: |-
    ${values}%{ if longhorn_v2_enabled }
---
apiVersion: storage.k8s.io/v1
kind: StorageClass
metadata:
  name: longhorn-v2
provisioner: driver.longhorn.io
allowVolumeExpansion: true
reclaimPolicy: Delete
volumeBindingMode: Immediate
parameters:
  dataEngine: "v2"
  numberOfReplicas: "${longhorn_replica_count}"
  staleReplicaTimeout: "30"
  fsType: "${longhorn_fstype}"%{ endif }

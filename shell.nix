{ pkgs ? import <nixpkgs> {}}:

pkgs.mkShell {
  packages = [
    pkgs.fluxcd
    pkgs.just
    pkgs.k3d
    pkgs.go
    pkgs.kustomize
    pkgs.kubeconform
    pkgs.kubernetes-helm
    pkgs.kubectl
    pkgs.curl
    pkgs.iptables
    pkgs.jq
    pkgs.yq-go
    pkgs.nodejs_24
  ];
}

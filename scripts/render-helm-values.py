#!/usr/bin/env python3
"""Render the runtime Helm values used by both deployment paths.

`scripts/deploy.sh deploy-app` (local helm) and `scripts/remote-deploy.sh bundle`
(bundle executed on the bastion) must produce the same values, so the ELB/Ingress
wiring lives here and nowhere else.

Three modes, chosen by the Terraform output `elb_mode`:

  ingress     The CCE ELB Ingress controller creates the internal dedicated ELB
              from `kubernetes.io/elb.autocreate`. The chart Service stays
              ClusterIP and the Ingress owns 443.
  standalone  Terraform owns the ELB; the Service is a LoadBalancer bound to it
              through `kubernetes.io/elb.id`.
  gateway     The CCE Envoy Gateway add-on owns the ELB: the chart creates a
              Gateway + HTTPRoute and the response-header EnvoyExtensionPolicy.
              HTTPS 443 when --gateway-tls is given (deploy-app has created the
              kubernetes.io/tls Secret from CSMS), otherwise HTTP 80. The ELB
              certificate id cannot be used: Envoy terminates TLS itself.

Both modes render the ELB listener access-control annotations when the VPC IP
address group exists: that allow-list, not a security group or subnet ACL, is
what restricts which clients reach the ELB's private IP.
"""

from __future__ import annotations

import argparse
import json
import sys

try:
    import yaml
except ImportError:  # pragma: no cover - PyYAML is a documented requirement
    sys.exit("PyYAML is required: pip install pyyaml")


# kubernetes.io/tls Secret deploy-app creates from the CSMS secret; the chart
# only references it by name.
GATEWAY_TLS_SECRET = "litellm-gateway-tls"


def ingress_annotations(cert_id: str, spec: dict, acl_id: str) -> dict:
    """Annotations for a CCE-created ELB (dedicated, internal, L7)."""
    autocreate = {
        "type": "inner",
        "name": spec["name"],
        "available_zone": spec["available_zone"],
        "elb_virsubnet_ids": spec["elb_virsubnet_ids"],
        "vip_subnet_cidr_id": spec["vip_subnet_cidr_id"],
        "l7_flavor_name": spec["l7_flavor_name"],
        # Dedicated ELB requires both flavors; "" means "no L4 listener".
        "l4_flavor_name": "",
    }
    # The listener port has to match the protocol: a cert means HTTPS on 443,
    # no cert means plain HTTP on 80. Publishing HTTP on 443 makes the ELB private IP
    # unreachable from anything that probes 80 (including our own smoke test).
    port = "443" if cert_id else "80"
    annotations = {
        "kubernetes.io/elb.class": spec.get("class", "performance"),
        "kubernetes.io/elb.port": port,
        "kubernetes.io/elb.autocreate": json.dumps(autocreate, separators=(",", ":")),
    }
    if cert_id:
        annotations["kubernetes.io/elb.protocol-port"] = f"https:{port}"
        annotations["kubernetes.io/elb.cert-id"] = cert_id
    else:
        annotations["kubernetes.io/elb.protocol-port"] = f"http:{port}"
    annotations.update(_acl_annotations(acl_id))
    return annotations


def _acl_annotations(acl_id: str) -> dict:
    """Listener access control: the only mechanism that filters ELB clients.

    Huawei Cloud documents that the load balancer's private IP is not filtered
    by the network ACL of its subnet, so the allow-list lives on the listener
    and references a VPC IP address group.
    """
    if not acl_id:
        return {}
    return {
        "kubernetes.io/elb.acl-id": acl_id,
        "kubernetes.io/elb.acl-status": "on",
        "kubernetes.io/elb.acl-type": "white",
    }


def service_annotations(cert_id: str, elb_id: str, acl_id: str) -> dict:
    """Annotations for the Terraform-owned ELB (standalone mode)."""
    port = "443" if cert_id else "80"
    annotations = {
        "kubernetes.io/elb.id": elb_id,
        "kubernetes.io/elb.class": "performance",
        "kubernetes.io/elb.port": port,
    }
    if cert_id:
        annotations["kubernetes.io/elb.protocol-port"] = f"https:{port}"
        annotations["kubernetes.io/elb.cert-id"] = cert_id
    else:
        annotations["kubernetes.io/elb.protocol-port"] = f"http:{port}"
    annotations.update(_acl_annotations(acl_id))
    return annotations


def gateway_annotations(spec: dict) -> dict:
    """CCE Envoy Gateway's autocreate annotation: class + the ELB v3 JSON.

    The add-on's mutating webhook reads this from the EnvoyProxy's
    envoyService.annotations. The inner ELB JSON is the same shape the CCE
    Ingress annotation uses, but the backend subnet is the app subnet because
    that is where the pods are; the frontend subnet only carries the ELB IP.
    """
    autocreate = {
        "type": spec.get("type") or "inner",
        "name": spec.get("name") or "",
        "vip_subnet_cidr_id": spec.get("vip_subnet_cidr_id") or "",
        "elb_virsubnet_ids": spec.get("elb_virsubnet_ids") or [],
        "available_zone": spec.get("available_zone") or [],
        # The Envoy data plane is a plain TCP Service, so CCE requires an L4
        # flavor; l7_flavor_name is rejected with
        # "elb V3 l4_flavor_name/l4_flavor_id field must be specified".
        "l4_flavor_name": spec.get("l4_flavor_name") or "L4_flavor.elb.pro.max",
    }
    return {
        "kubernetes.io/elb.envoy.autocreate": json.dumps(
            {
                "kubernetes.io/elb.class": spec.get("class") or "performance",
                "kubernetes.io/elb.autocreate": json.dumps(autocreate, separators=(",", ":")),
            },
            separators=(",", ":"),
        )
    }


def render(
    src: str,
    image: str,
    mode: str,
    elb_id: str,
    cert_id: str,
    ingress_spec: dict | None,
    acl_id: str,
    gateway_spec: dict | None = None,
    gateway_image: str = "",
    gateway_tls: bool = False,
) -> dict:
    values = yaml.safe_load(open(src, encoding="utf-8")) or {}
    repository, _, tag = image.rpartition(":")
    values.setdefault("image", {}).update({"repository": repository, "tag": tag})

    if mode == "ingress":
        if not ingress_spec:
            sys.exit("elb_mode = ingress but the terraform output ingress_elb is empty")
        values["service"] = dict(values.get("service") or {})
        # NodePort, not ClusterIP: on an overlay cluster the ELB has no pod-IP
        # pass-through, so CCE registers node:nodePort as pool members. With
        # ClusterIP the pool stays empty and the ELB accepts then hangs up.
        values["service"].update({"type": "NodePort", "port": 4000, "annotations": {}})
        values["ingress"] = {
            "enabled": True,
            "className": ingress_spec.get("className", "cce"),
            "annotations": ingress_annotations(cert_id, ingress_spec, acl_id),
            "host": "",
            "path": "/",
            "pathType": "Prefix",
        }
    elif mode == "gateway":
        if cert_id:
            sys.exit(
                "elb_mode = gateway terminates TLS in the Gateway from a kubernetes.io/tls "
                "Secret; certificate_id is an ELB certificate and cannot be used here. "
                "Keep tls_mode = none and set gateway_tls_csms_secret_name for HTTPS 443."
            )
        values["service"] = dict(values.get("service") or {})
        values["service"].update({"type": "ClusterIP", "port": 4000, "annotations": {}})
        values["ingress"] = {"enabled": False}
        gateway = {
            "enabled": True,
            "className": "envoy-gateway",
            "host": "",
            # Same rule as the ELB modes: certificate -> HTTPS 443, none -> HTTP 80.
            "port": 443 if gateway_tls else 80,
            "tls": {"enabled": gateway_tls, "secretName": GATEWAY_TLS_SECRET if gateway_tls else ""},
            "responseHeaderWhitelist": {"enabled": True},
        }
        if gateway_spec:
            gateway["envoyProxy"] = {
                "enabled": True,
                "name": "litellm-proxy",
                "annotations": gateway_annotations(gateway_spec),
            }
            # Envoy Gateway's built-in default image is docker.io; the nodes have
            # no public egress, so the add-on's hwofficial SWR image must be set
            # explicitly on the EnvoyProxy whenever we override its spec. The
            # CCE fork takes a full repository:tag string.
            if gateway_image:
                gateway["envoyProxy"]["envoyImage"] = gateway_image
        values["gateway"] = gateway
    else:
        if not elb_id:
            sys.exit("elb_mode = standalone but loadbalancer_id is empty; did apply-infra finish?")
        values["service"] = dict(values.get("service") or {})
        values["service"].update(
            {"type": "LoadBalancer", "port": 443, "annotations": service_annotations(cert_id, elb_id, acl_id)}
        )
        values.setdefault("ingress", {})["enabled"] = False
    return values


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--src", required=True, help="values rendered by preflight.py")
    parser.add_argument("--dst", required=True, help="output values file")
    parser.add_argument("--image", required=True, help="repository:tag")
    parser.add_argument("--mode", default="ingress", choices=["ingress", "standalone", "gateway"])
    parser.add_argument("--elb-id", default="")
    parser.add_argument("--cert-id", default="")
    parser.add_argument("--acl-id", default="", help="VPC IP address group id for the ELB listener allow-list")
    parser.add_argument("--ingress-json", default="null", help="terraform output -json ingress_elb")
    parser.add_argument("--gateway-json", default="null", help="terraform output -json gateway_elb")
    parser.add_argument("--gateway-image", default="", help="terraform output gateway_envoy_image")
    parser.add_argument(
        "--gateway-tls",
        default="false",
        help="terraform output gateway_tls_enabled: true renders an HTTPS 443 listener",
    )
    args = parser.parse_args()

    spec = json.loads(args.ingress_json) if args.ingress_json.strip() not in ("", "null") else None
    gateway_spec = json.loads(args.gateway_json) if args.gateway_json.strip() not in ("", "null") else None
    values = render(
        args.src,
        args.image,
        args.mode,
        args.elb_id,
        args.cert_id,
        spec,
        args.acl_id,
        gateway_spec,
        args.gateway_image,
        args.gateway_tls.strip().lower() == "true",
    )
    with open(args.dst, "w", encoding="utf-8") as handle:
        yaml.safe_dump(values, handle, sort_keys=False)


if __name__ == "__main__":
    main()

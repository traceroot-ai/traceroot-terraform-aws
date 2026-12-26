#!/usr/bin/env python3
"""Exercise release/DNS gating with Terraform itself, without an AWS account.

Evaluate the module's actual HCL expressions in a provider-free temporary root.
The normal CI terraform validate still checks the full provider/module schema.
"""

import json
import re
import subprocess
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def read(path: str) -> str:
    return (ROOT / path).read_text()


def capture(pattern: str, source: str) -> str:
    match = re.search(pattern, source, re.MULTILINE | re.DOTALL)
    if match is None:
        raise AssertionError(f"Expected Terraform expression: {pattern}")
    return match.group(1)


def resource_count(source: str, kind: str, name: str) -> str:
    return capture(rf'(?:resource|data) "{kind}" "{name}" \{{\n\s*count\s*= ([^\n]+)', source)


def evaluate(directory: Path, expression: str, **overrides: str):
    variables = {"domain": "example.com", "image_tag": "sha-example", **overrides}
    result = subprocess.run(
        ["terraform", "console", *(f"-var={name}={value}" for name, value in variables.items())],
        input=f"jsonencode({expression})\n",
        capture_output=True,
        text=True,
        cwd=directory,
        check=True,
    )
    return json.loads(json.loads(result.stdout))


def main() -> None:
    release, dns, alarms = read("traceroot.tf"), read("dns.tf"), read("alb_alarms.tf")
    variables = read("variables.tf")
    declarations = [
        capture(rf'^(variable "{name}" \{{.*?^\}})', variables)
        for name in (
            "manage_app_release", "external_app_ingress_ready", "domain", "mcp_domain",
            "enable_sql_gateway", "verify_sql_gateway", "traceroot_helm_chart_version",
            "agentid_oauth_client_id", "image_tag",
        )
    ]
    expressions = [
        f"{name} = " + capture(rf"^\s*{name}\s*= ([^\n]+)", source)
        for source, name in (
            (dns, "app_ingress_ready"), (dns, "mcp_enabled"), (dns, "mcp_in_app_zone"),
            (alarms, "alb_monitoring_enabled"),
        )
    ]
    expressions.append(capture(r"(^  _chart_semver .*?^  \]\))", release))
    counts = [
        (release, "helm_release", "traceroot"),
        (dns, "aws_lb", "ingress"),
        (dns, "aws_route53_record", "app"),
        (dns, "aws_route53_record", "mcp"),
        (dns, "aws_acm_certificate", "app"),
        (dns, "aws_acm_certificate_validation", "app"),
        (alarms, "aws_sns_topic", "alb_alarms"),
        (alarms, "aws_cloudwatch_metric_alarm", "alb_5xx"),
        (alarms, "aws_cloudwatch_metric_alarm", "alb_target_5xx"),
        (alarms, "aws_cloudwatch_metric_alarm", "alb_latency"),
    ]
    names = [f"{kind}_{name}" for _, kind, name in counts]
    expressions += [
        f"{label} = {resource_count(source, kind, name)}"
        for label, (source, kind, name) in zip(names, counts)
    ]
    # The moved block must keep existing state associated with the counted release.
    capture(r"(moved \{\s*from\s*= helm_release\.traceroot\s+to\s*= helm_release\.traceroot\[0\]\s*\})", release)
    capture(r"(for_each\s*= local\.alb_monitoring_enabled \? local\.alb_target_groups : \{\})", alarms)
    capture(r"(for_each\s*= data\.aws_lb_target_group\.ingress)", alarms)

    with tempfile.TemporaryDirectory() as directory:
        path = Path(directory)
        (path / "main.tf").write_text(
            "\n\n".join(declarations) + "\nlocals {\n" + "\n".join(expressions) + "\n}\n"
        )
        expression = "[" + ", ".join(f"local.{name}" for name in names) + "]"
        scenarios = [
            ("default", {}, [1, 1, 1, 0, 1, 1, 1, 1, 1, 1]),
            ("external bootstrap", {"manage_app_release": "false"}, [0, 0, 0, 0, 1, 1, 0, 0, 0, 0]),
            ("external with MCP before ingress", {"manage_app_release": "false", "mcp_domain": "mcp.example.com"}, [0, 0, 0, 0, 1, 1, 0, 0, 0, 0]),
            ("external after ingress", {"manage_app_release": "false", "external_app_ingress_ready": "true", "mcp_domain": "mcp.example.com"}, [0, 1, 1, 1, 1, 1, 1, 1, 1, 1]),
            ("external without domain", {"manage_app_release": "false", "external_app_ingress_ready": "true", "domain": ""}, [0] * 10),
        ]
        for label, inputs, expected in scenarios:
            actual = evaluate(path, expression, **inputs)
            assert actual == expected, f"{label}: expected {expected}, got {actual}"
            print(f"PASS: {label}")

        for inputs, expected in (
            ({"enable_sql_gateway": "true", "traceroot_helm_chart_version": "1.0.1"}, 1),
            ({"verify_sql_gateway": "true"}, 1),
            ({"enable_sql_gateway": "true", "verify_sql_gateway": "true", "traceroot_helm_chart_version": "1.2.3"}, 0),
            ({"mcp_domain": "example.com"}, 2),
        ):
            actual = evaluate(path, "length(local.app_release_configuration_errors)", **inputs)
            assert actual == expected, f"{inputs}: expected {expected} configuration errors, got {actual}"
            print(f"PASS: chart compatibility {inputs}")


if __name__ == "__main__":
    main()

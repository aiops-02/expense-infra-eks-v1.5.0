"""Secret scrubbing (spec §5.6). Runs on every tool result before Bedrock and on every
message before Slack and GitHub. Patterns err on the side of redacting too much."""

from __future__ import annotations

import re

_PATTERNS: list[tuple[re.Pattern[str], str]] = [
    # PEM private keys (multi-line)
    (re.compile(r"-----BEGIN [A-Z ]*PRIVATE KEY-----.*?-----END [A-Z ]*PRIVATE KEY-----", re.S), "[private-key]"),
    # Slack webhooks and tokens
    (re.compile(r"https://hooks\.slack\.com/[A-Za-z0-9/_\-]+"), "[slack-webhook]"),
    (re.compile(r"\bxox[abprs]-[A-Za-z0-9\-]{10,}"), "[slack-token]"),
    # GitHub tokens
    (re.compile(r"\b(?:github_pat_[A-Za-z0-9_]{20,}|gh[pousr]_[A-Za-z0-9]{30,})"), "[github-token]"),
    # AWS access key IDs and secret keys in key=value form
    (re.compile(r"\b(?:AKIA|ASIA)[A-Z0-9]{16}\b"), "[aws-access-key]"),
    (re.compile(r"(?i)(aws_secret_access_key|aws_session_token)(\s*[:=]\s*)[\"']?[A-Za-z0-9/+=]{16,}"), r"\1\2[redacted]"),
    # JWTs
    (re.compile(r"\beyJ[A-Za-z0-9_\-]{5,}\.eyJ[A-Za-z0-9_\-]{5,}\.[A-Za-z0-9_\-]{5,}"), "[jwt]"),
    # Authorization headers
    (re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=\-]{8,}"), r"\1 [redacted]"),
    # key=value / "key":"value" secrets
    (
        re.compile(
            r"(?i)([\"']?\b(?:password|passwd|pwd|secret|token|api[_-]?key|apikey|client[_-]?secret|"
            r"mysql_root_password|db_password)\b[\"']?\s*[:=]\s*)(\"[^\"]*\"|'[^']*'|[^\s,;&}\]]+)"
        ),
        r"\1[redacted]",
    ),
    # URLs with credentials: scheme://user:pass@host
    (re.compile(r"\b([a-z][a-z0-9+.\-]*://)[^\s:/@]+:[^\s@/]+@"), r"\1[redacted]@"),
]

_EMAIL = re.compile(r"\b[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}\b")


def redact(text: str, *, emails: bool = True) -> str:
    if not text:
        return text
    for pattern, repl in _PATTERNS:
        text = pattern.sub(repl, text)
    if emails:
        text = _EMAIL.sub("[email]", text)
    return text

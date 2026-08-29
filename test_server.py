"""Self-check: `uv run test_server.py`. No network, no ServiceNow instance needed."""

import os

os.environ.setdefault("SERVICENOW_INSTANCE_URL", "https://example.service-now.com/")

import server  # noqa: E402


def fake_headers(**kw):
    server.get_http_headers = lambda include=None: kw


def test_token_extraction():
    fake_headers(authorization="Bearer abc123")
    assert server._token() == "abc123"

    fake_headers(authorization="bearer abc123")  # case-insensitive scheme
    assert server._token() == "abc123"

    fake_headers(**{"x-amzn-bedrock-agentcore-runtime-custom-servicenow-token": "raw-token"})
    assert server._token() == "raw-token"

    fake_headers(**{"x-amzn-bedrock-agentcore-runtime-custom-servicenow-token": "Bearer xyz"})
    assert server._token() == "xyz"

    # On AgentCore, Authorization holds the SigV4 signature -- never treat it as a token.
    fake_headers(authorization="AWS4-HMAC-SHA256 Credential=AKIA/x, Signature=deadbeef",
                 **{"x-amzn-bedrock-agentcore-runtime-custom-servicenow-token": "real"})
    assert server._token() == "real"

    fake_headers(authorization="AWS4-HMAC-SHA256 Credential=AKIA/x, Signature=deadbeef")
    try:
        server._token()
        raise AssertionError("SigV4 signature must not be accepted as a token")
    except ValueError:
        pass

    fake_headers()
    try:
        server._token()
        raise AssertionError("missing token should raise")
    except ValueError as e:
        assert "Missing token" in str(e)


def test_sys_id_passthrough():
    # A raw sys_id must not trigger a lookup; an INC number must.
    server._call = lambda *a, **k: (_ for _ in ()).throw(AssertionError("no lookup expected"))
    assert server._sys_id("1c741bd70b2322007518478d83673af3") == "1c741bd70b2322007518478d83673af3"

    server._call = lambda *a, **k: [{"sys_id": "SYS"}]
    assert server._sys_id("INC0010023") == "SYS"

    server._call = lambda *a, **k: []
    try:
        server._sys_id("INC0000000")
        raise AssertionError("unknown number should raise")
    except ValueError as e:
        assert "No incident" in str(e)

    # The ref lands in a URL path; anything but a number or sys_id must be refused.
    server._call = lambda *a, **k: (_ for _ in ()).throw(AssertionError("no lookup expected"))
    for bad in ("../sys_user", "../../../..", "abc", "", "INC1/../sys_user",
                "1c741bd70b2322007518478d83673af3/../sys_user"):
        try:
            server._sys_id(bad)
            raise AssertionError(f"{bad!r} should be rejected")
        except ValueError as e:
            assert "Expected an incident number" in str(e)


def test_instance_url_normalised():
    assert server.INSTANCE == "https://example.service-now.com"
    assert server.TABLE.endswith("/api/now/table/incident")


if __name__ == "__main__":
    test_token_extraction()
    test_sys_id_passthrough()
    test_instance_url_normalised()
    print("ok")

"""ServiceNow incident MCP server. Bearer token from the caller's header is
forwarded straight to ServiceNow -- no credentials stored server-side."""

import os
import re

import httpx
from fastmcp import FastMCP
from fastmcp.server.dependencies import get_http_headers

INSTANCE = os.environ["SERVICENOW_INSTANCE_URL"].rstrip("/")
TABLE = f"{INSTANCE}/api/now/table/incident"
FIELDS = (
    "sys_id,number,short_description,description,state,priority,impact,urgency,"
    "assigned_to,assignment_group,caller_id,opened_at,sys_updated_on,close_code,close_notes"
)

# Every tool returns the same shape: labels, not codes, and no reference-link wrappers.
_OUT = {"sysparm_fields": FIELDS, "sysparm_display_value": "true",
        "sysparm_exclude_reference_link": "true"}

mcp = FastMCP("servicenow-incidents")


def _token() -> str:
    h = get_http_headers(include={"authorization"})
    # Deployed, the token rides the custom header (Authorization holds the SigV4 signature).
    # Locally, plain Authorization: Bearer works.
    raw = (h.get("x-amzn-bedrock-agentcore-runtime-custom-servicenow-token")
           or h.get("authorization", ""))
    if raw.startswith("AWS4-"):
        raw = ""  # SigV4 signature, not a ServiceNow token
    token = raw[7:] if raw.lower().startswith("bearer ") else raw
    if not token:
        raise ValueError("Missing token. Send Authorization: Bearer <token>, or "
                         "X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token on AgentCore.")
    return token


def _call(method: str, url: str, **kw) -> dict | list:
    r = httpx.request(
        method,
        url,
        headers={"Authorization": f"Bearer {_token()}", "Accept": "application/json"},
        timeout=30,
        **kw,
    )
    if r.status_code >= 400:
        raise ValueError(f"ServiceNow {r.status_code}: {r.text[:500]}")
    return r.json().get("result", [])


def _sys_id(ref: str) -> str:
    """Accept an INC number or a raw sys_id. Strictly validated: this value lands in a URL
    path, so anything looser lets a caller walk out of the incident table."""
    if re.fullmatch(r"[0-9a-fA-F]{32}", ref):
        return ref
    if not re.fullmatch(r"INC\d+", ref, re.I):
        raise ValueError(f"Expected an incident number (INC0010023) or 32-char sys_id, got {ref!r}")
    rows = _call("GET", TABLE, params={"sysparm_query": f"number={ref}", "sysparm_limit": 1,
                                       "sysparm_fields": "sys_id"})
    if not rows:
        raise ValueError(f"No incident {ref}")
    return rows[0]["sys_id"]


@mcp.tool
def list_incidents(query: str = "", limit: int = 20, offset: int = 0) -> list[dict]:
    """List/search incidents.

    query: ServiceNow encoded query, e.g. "active=true^state!=6^ORDERBYDESCsys_created_on"
           or "assigned_to.user_name=abel.tuter^priority<=2". Empty = all active.
    """
    return _call("GET", TABLE, params={
        **_OUT,
        "sysparm_query": query or "active=true^ORDERBYDESCsys_created_on",
        "sysparm_limit": min(limit, 100),
        "sysparm_offset": offset,
    })


@mcp.tool
def get_incident(incident: str) -> dict:
    """Get one incident by number (INC0010023) or sys_id, including work notes and comments."""
    sys_id = _sys_id(incident)
    record = _call("GET", f"{TABLE}/{sys_id}", params=_OUT)
    # Journal fields read back empty on the record itself; pull the thread separately.
    # sys_journal_field is often ACL-blocked for non-admin users, so don't fail the whole read.
    try:
        record["journal"] = _call("GET", f"{INSTANCE}/api/now/table/sys_journal_field", params={
            "sysparm_query": f"element_id={sys_id}^elementINwork_notes,comments^ORDERBYDESCsys_created_on",
            "sysparm_limit": 50,
            "sysparm_fields": "element,value,sys_created_on,sys_created_by",
        })
    except ValueError as e:
        record["journal"] = f"unavailable: {e}"
    return record


@mcp.tool
def create_incident(short_description: str, description: str = "", caller_id: str = "",
                    assignment_group: str = "", impact: str = "", urgency: str = "") -> dict:
    """Create an incident. caller_id/assignment_group take a sys_id.
    impact/urgency: "1" High, "2" Medium, "3" Low (priority is derived, never set directly)."""
    body = {k: v for k, v in {
        "short_description": short_description, "description": description, "caller_id": caller_id,
        "assignment_group": assignment_group, "impact": impact, "urgency": urgency,
    }.items() if v}
    return _call("POST", TABLE, json=body, params=_OUT)


@mcp.tool
def update_incident(incident: str, fields: dict) -> dict:
    """Update fields on an incident (by number or sys_id).
    fields takes raw values, not display labels, e.g.
    {"state": "2", "assigned_to": "<sys_id>", "urgency": "1"}.
    Do not set priority (derived) or resolve here -- use resolve_incident."""
    return _call("PATCH", f"{TABLE}/{_sys_id(incident)}", json=fields, params=_OUT)


@mcp.tool
def add_comment(incident: str, text: str, internal: bool = True) -> dict:
    """Append a note. internal=True -> work_notes (staff only), False -> comments (customer visible)."""
    field = "work_notes" if internal else "comments"
    return _call("PATCH", f"{TABLE}/{_sys_id(incident)}", json={field: text},
                 params={"sysparm_fields": "number,sys_updated_on"})


@mcp.tool
def resolve_incident(incident: str, close_code: str, close_notes: str) -> dict:
    """Resolve an incident (state=6). close_code must be an exact instance choice value,
    e.g. "Solution provided" or "Resolved by caller"; list them with
    GET /api/now/table/sys_choice?sysparm_query=name=incident^element=close_code.
    State + code + notes must go in one write, so they do."""
    result = _call("PATCH", f"{TABLE}/{_sys_id(incident)}",
                   json={"state": "6", "close_code": close_code, "close_notes": close_notes},
                   params=_OUT)
    # ServiceNow returns 200 even when a state-model rule silently blocks the transition.
    if str(result.get("state")) not in ("6", "Resolved"):
        raise ValueError(f"Resolve did not take effect; state is {result.get('state')!r}. "
                         "Check the instance state model or close_code validity.")
    return result


if __name__ == "__main__":
    mcp.run(transport="http", host="0.0.0.0", port=int(os.getenv("PORT", 8000)),
            path="/mcp", stateless_http=True)

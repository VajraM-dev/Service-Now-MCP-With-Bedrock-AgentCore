# Tool reference

Six tools, all thin wrappers over the ServiceNow Table API on `incident`. Every call forwards the
caller's bearer token straight to ServiceNow (`Authorization: Bearer <token>` locally, or
`X-Amzn-Bedrock-AgentCore-Runtime-Custom-ServiceNow-Token` on AgentCore), so the tools can do exactly
what that user's roles and ACLs allow — nothing more.

Any ServiceNow response with status >= 400 is raised as an error of the form
`ServiceNow <status>: <first 500 chars of body>`.

---

## `list_incidents`

Search or list incidents. `GET /api/now/table/incident`.

| Parameter | Type | Default | Notes |
|---|---|---|---|
| `query` | `str` | `""` | ServiceNow encoded query. Empty falls back to `active=true^ORDERBYDESCsys_created_on`. |
| `limit` | `int` | `20` | Clamped server-side to `min(limit, 100)`. |
| `offset` | `int` | `0` | Row offset, for paging. |

**Returns** a list of incident dicts in the [common shape](#common-response-shape). Empty list when
nothing matches.

JSON-RPC `tools/call`:

```json
{
  "jsonrpc": "2.0",
  "id": 1,
  "method": "tools/call",
  "params": {
    "name": "list_incidents",
    "arguments": {
      "query": "active=true^priority=1^ORDERBYDESCsys_created_on",
      "limit": 2
    }
  }
}
```

Response (result content, abbreviated):

```json
[
  {
    "sys_id": "9c573169c611228700193229fff72400",
    "number": "INC0010023",
    "short_description": "Email server unreachable",
    "description": "Users in the Bangalore office cannot reach mail.example.com.",
    "state": "In Progress",
    "priority": "1 - Critical",
    "impact": "1 - High",
    "urgency": "1 - High",
    "assigned_to": "Abel Tuter",
    "assignment_group": "Network",
    "caller_id": "Bud Richman",
    "opened_at": "2026-08-28 09:14:02",
    "sys_updated_on": "2026-08-29 07:41:55",
    "close_code": "",
    "close_notes": ""
  }
]
```

---

## `get_incident`

One incident, plus its journal thread.

| Parameter | Type | Default | Notes |
|---|---|---|---|
| `incident` | `str` | — | Incident number (`INC0010023`) or 32-char sys_id. |

A number is resolved to a sys_id with a lookup query first, then the record is fetched from
`GET /api/now/table/incident/{sys_id}`. Work notes and comments are fetched in a **second** call to
`sys_journal_field` (query `element_id=<sys_id>^elementINwork_notes,comments^ORDERBYDESCsys_created_on`,
limit 50, fields `element,value,sys_created_on,sys_created_by`) and attached as `journal`.

**Returns** the common shape plus a `journal` key: either a list of journal entries, or the string
`"unavailable: <error>"` if the journal read failed.

Example — `get_incident(incident="INC0010023")`:

```json
{
  "number": "INC0010023",
  "state": "In Progress",
  "priority": "1 - Critical",
  "journal": [
    {
      "element": "work_notes",
      "value": "Failover to the secondary MX completed.",
      "sys_created_on": "2026-08-29 07:41:55",
      "sys_created_by": "abel.tuter"
    },
    {
      "element": "comments",
      "value": "We are on it, ETA 30 minutes.",
      "sys_created_on": "2026-08-28 09:31:10",
      "sys_created_by": "abel.tuter"
    }
  ]
}
```

If the caller lacks read access to `sys_journal_field`, the record still comes back:
`"journal": "unavailable: ServiceNow 403: ..."`.

---

## `create_incident`

`POST /api/now/table/incident`.

| Parameter | Type | Default | Notes |
|---|---|---|---|
| `short_description` | `str` | — | Required. |
| `description` | `str` | `""` | Long description. |
| `caller_id` | `str` | `""` | sys_id of a `sys_user` record. |
| `assignment_group` | `str` | `""` | sys_id of a `sys_user_group` record. |
| `impact` | `str` | `""` | `"1"` High, `"2"` Medium, `"3"` Low. |
| `urgency` | `str` | `""` | `"1"` High, `"2"` Medium, `"3"` Low. |

Empty-string parameters are dropped from the POST body, so ServiceNow applies its own defaults
(typically impact/urgency `3`, state `1 - New`).

**Returns** the newly created record in the common shape — read `number` from it.

Example — `create_incident(short_description="VPN drops every 10 minutes", impact="2", urgency="1")`:

```json
{
  "sys_id": "b7f19a2ec3a11210f0d5b2e2c1d3e4f5",
  "number": "INC0010044",
  "short_description": "VPN drops every 10 minutes",
  "state": "New",
  "priority": "2 - High",
  "impact": "2 - Medium",
  "urgency": "1 - High",
  "assigned_to": "",
  "opened_at": "2026-08-29 11:02:44"
}
```

!!! note
    `priority` is never sent. ServiceNow derived `2 - High` from impact `2` + urgency `1`.

---

## `update_incident`

`PATCH /api/now/table/incident/{sys_id}`.

| Parameter | Type | Default | Notes |
|---|---|---|---|
| `incident` | `str` | — | Number or sys_id. |
| `fields` | `dict` | — | Field/value pairs written verbatim to ServiceNow. |

`fields` takes **raw values, not display labels**: `{"state": "2", "urgency": "1",
"assigned_to": "<sys_id>"}`, never `{"state": "In Progress"}`.

**Returns** the updated record in the common shape.

Example — `update_incident(incident="INC0010044", fields={"state": "2", "assigned_to":
"62826bf03710200044e0bfc8bcbe5df1"})` returns the record with `"state": "In Progress"` and
`"assigned_to": "Abel Tuter"`.

!!! warning
    Do not put `priority` in `fields` — it is derived from impact and urgency. Do not resolve here
    either; use [`resolve_incident`](#resolve_incident), which writes state, close code, and close
    notes in one PATCH.

---

## `add_comment`

Appends to a journal field. `PATCH /api/now/table/incident/{sys_id}`.

| Parameter | Type | Default | Notes |
|---|---|---|---|
| `incident` | `str` | — | Number or sys_id. |
| `text` | `str` | — | The note body. |
| `internal` | `bool` | `True` | `True` writes `work_notes` (staff only); `False` writes `comments` (customer visible). |

**Returns** only `{"number": ..., "sys_updated_on": ...}` — this is the one tool that does not use
the common field set.

Example — `add_comment(incident="INC0010044", text="Replaced the concentrator cert.")`:

```json
{"number": "INC0010044", "sys_updated_on": "2026-08-29 11:19:07"}
```

---

## `resolve_incident`

Sets state to Resolved (`6`) together with the resolution code and notes, in a single PATCH.

| Parameter | Type | Default | Notes |
|---|---|---|---|
| `incident` | `str` | — | Number or sys_id. |
| `close_code` | `str` | — | Must be an exact instance choice value — see [close_code values](#close_code-values). |
| `close_notes` | `str` | — | Resolution notes. |

After the write, the tool checks the returned `state`. If it is neither `"6"` nor `"Resolved"`, it
raises `Resolve did not take effect; state is <value>. Check the instance state model or close_code
validity.`

**Returns** the resolved record in the common shape, with `close_code` and `close_notes` populated.

Example — `resolve_incident(incident="INC0010044", close_code="Solution provided",
close_notes="Renewed the expired VPN concentrator certificate.")`:

```json
{
  "number": "INC0010044",
  "state": "Resolved",
  "close_code": "Solution provided",
  "close_notes": "Renewed the expired VPN concentrator certificate.",
  "sys_updated_on": "2026-08-29 11:26:31"
}
```

---

## Common response shape

The five record-returning tools (`list_incidents`, `get_incident`, `create_incident`,
`update_incident`, `resolve_incident`) all send the same `_OUT` query params:

| Param | Value | Effect |
|---|---|---|
| `sysparm_fields` | the `FIELDS` constant | Fixed, flat field set. |
| `sysparm_display_value` | `true` | Labels instead of codes. |
| `sysparm_exclude_reference_link` | `true` | Reference fields are plain strings, not `{"value": ..., "link": ...}` objects. |

So the output is always flat, label-valued, and identical across tools.

`FIELDS`, in order:

```
sys_id, number, short_description, description, state, priority, impact, urgency,
assigned_to, assignment_group, caller_id, opened_at, sys_updated_on, close_code, close_notes
```

Because `sysparm_display_value=true`, `state` comes back as `"Resolved"`, not `"6"`; `impact` as
`"3 - Low"`, not `"3"`; `assigned_to` as `"Abel Tuter"`, not a sys_id.

!!! warning
    Reads return labels, writes take raw values. `update_incident` and `create_incident` must be
    given `"2"`, not `"In Progress"`, even though that is what the response shows back.

`add_comment` is the exception: it requests `sysparm_fields=number,sys_updated_on` only, so it
returns just those two keys and no display-value handling.

---

## Incident field reference

**`state`**

| Code | Label |
|---|---|
| 1 | New |
| 2 | In Progress |
| 3 | On Hold |
| 6 | Resolved |
| 7 | Closed |
| 8 | Canceled |

**`impact` / `urgency`** — same scale for both:

| Code | Label |
|---|---|
| 1 | High |
| 2 | Medium |
| 3 | Low |

**`priority`** — derived by ServiceNow from impact + urgency:

| Impact \ Urgency | 1 High | 2 Medium | 3 Low |
|---|---|---|---|
| **1 High** | 1 - Critical | 2 - High | 3 - Moderate |
| **2 Medium** | 2 - High | 3 - Moderate | 4 - Low |
| **3 Low** | 3 - Moderate | 4 - Low | 5 - Planning |

!!! warning
    `priority` is a derived field. Never write it directly — set `impact` and `urgency` and let
    ServiceNow compute it. Writing `priority` is either ignored or immediately overwritten by the
    priority business rule.

---

## `close_code` values

Exact valid values on this project's PDI, verified by querying `sys_choice`:

- `No resolution provided`
- `Resolved by request`
- `Resolved by caller`
- `Solution provided`
- `Duplicate`
- `Resolved by change`
- `Workaround provided`
- `Known error`
- `Resolved by problem`
- `User error`

Choice lists are instance-specific. To list them on any other instance:

```bash
curl -s -H "Authorization: Bearer $TOKEN" \
  "$SERVICENOW_INSTANCE_URL/api/now/table/sys_choice?sysparm_query=name%3Dincident%5Eelement%3Dclose_code&sysparm_fields=value"
```

!!! warning
    An invalid `close_code` does not come back as a validation error on that field. ServiceNow
    rejects the whole write with a **403 Data Policy Exception: The following fields are mandatory:
    Resolution code** — because the invalid value is discarded and the mandatory field then reads as
    empty. If `resolve_incident` returns that, check the spelling against the list above.

---

## Encoded queries

`sysparm_query` for `list_incidents` uses ServiceNow's encoded query syntax.

| Token | Meaning |
|---|---|
| `^` | AND |
| `^OR` | OR |
| `=` / `!=` | equals / not equals |
| `>` / `<` | greater / less than (also `>=`, `<=`) |
| `LIKE` | contains |
| `STARTSWITH` | prefix match |
| `IN` | value in comma-separated list |
| `ISEMPTY` | field is empty |
| `^ORDERBYDESCsys_created_on` | sort descending (`^ORDERBY<field>` for ascending) |

Dot-walking works: `assigned_to.user_name=abel.tuter`.

Practical examples:

```text
# Open P1s, newest first
active=true^priority=1^ORDERBYDESCsys_created_on

# Everything logged by one caller, still open
caller_id.user_name=bud.richman^state!=6^state!=7

# Unassigned and unresolved
assigned_toISEMPTY^stateIN1,2,3

# Updated in the last 24 hours
sys_updated_on>=javascript:gs.beginningOfYesterday()^ORDERBYDESCsys_updated_on

# Network group, high or critical, matching a keyword
assignment_group.name=Network^priority<=2^short_descriptionLIKEvpn
```

---

## Constraints and gotchas

**`limit` is clamped.** `list_incidents` sends `min(limit, 100)`. Asking for 500 gets you 100. Page
with `offset`.

**The `incident` argument is strictly validated.** It must match `INC\d+` (case-insensitive) or be
exactly 32 hex characters. Anything else raises `Expected an incident number (INC0010023) or 32-char
sys_id, got ...`.

!!! warning
    This is a security boundary, not a convenience check. The value is interpolated into a URL path;
    a looser pattern would let a caller walk out of the incident table into other tables.

**Writes take raw values.** `update_incident` sends `fields` through untouched. Display labels
(`"In Progress"`, `"3 - Low"`) will not be accepted as write values.

**Resolving is one atomic PATCH.** `resolve_incident` writes `state`, `close_code`, and `close_notes`
together because ServiceNow's data policy rejects them separately — setting state to 6 without a
resolution code fails the mandatory-field check.

**A 200 does not mean the resolve happened.** ServiceNow returns HTTP 200 even when a state-model
rule silently blocks the transition, so `resolve_incident` re-reads `state` from the response and
raises if it is not Resolved.

**Journal fields need a separate read.** `work_notes` and `comments` read back empty on the incident
record itself, so `get_incident` queries `sys_journal_field`. That table is commonly ACL-blocked for
non-admin users, so the call is wrapped: an ACL denial degrades to
`"journal": "unavailable: ..."` rather than failing the whole read.

"""Match Git review authors (name/email) to WorkFollow User accounts."""
from __future__ import annotations

import re
from collections.abc import Iterable

from app.models.auth import User

_SPLIT_RE = re.compile(r"[,，;\n]+")
_EMPLOYEE_NO_PATTERN = re.compile(r"^(?:\d{3,20}|[A-Za-z]{1,6}\d{2,20})$")


def parse_git_identities(raw: str | None) -> list[str]:
    if not raw:
        return []
    return [part.strip() for part in _SPLIT_RE.split(raw) if part.strip()]


def extract_employee_no(author_name: str | None, author_email: str | None = None) -> str | None:
    """Extract a corporate employee ID (pure digits or letter-prefix + digits) from Git author fields."""
    raw_name = (author_name or "").strip()
    if raw_name and _EMPLOYEE_NO_PATTERN.match(raw_name):
        return raw_name
    raw_email = (author_email or "").strip()
    if raw_email and "@" in raw_email:
        local = raw_email.split("@", 1)[0].strip()
        if local and _EMPLOYEE_NO_PATTERN.match(local):
            return local
    return None


def _email_local(value: str) -> str | None:
    if "@" not in value:
        return None
    local = value.split("@", 1)[0].strip().lower()
    return local if len(local) >= 2 else None


def user_identity_sets(user: User) -> tuple[set[str], set[str]]:
    """Return (exact_emails, all_alias_tokens) in lowercase for a user."""
    emails: set[str] = set()
    aliases: set[str] = set()
    emp_no = (getattr(user, "employee_no", None) or "").strip()
    if emp_no:
        aliases.add(emp_no.lower())
    if user.username:
        u = user.username.strip().lower()
        aliases.add(u)
        if "@" in u:
            emails.add(u)
            local = _email_local(u)
            if local:
                aliases.add(local)
    if user.nickname:
        aliases.add(user.nickname.strip().lower())
    for item in parse_git_identities(getattr(user, "git_identities", None)):
        lowered = item.lower()
        aliases.add(lowered)
        if "@" in lowered:
            emails.add(lowered)
            local = _email_local(lowered)
            if local:
                aliases.add(local)
    return emails, aliases


def match_user_for_author(
    members: Iterable[User],
    author_name: str | None,
    author_email: str | None = None,
) -> User | None:
    """Match a single author (email + name) to a unique team member."""
    clean_email = (author_email or "").strip().lower()
    clean_name = (author_name or "").strip().lower()
    if not clean_email and not clean_name:
        return None

    member_list = list(members)
    if not member_list:
        return None

    # Priority 0: Exact employee_no match against extracted employee ID.
    emp = extract_employee_no(author_name, author_email)
    if emp:
        emp_low = emp.lower()
        emp_hits = [
            u for u in member_list
            if ((getattr(u, "employee_no", None) or "").strip().lower() == emp_low)
            or (u.username and u.username.strip().lower() == emp_low)
        ]
        if len(emp_hits) == 1:
            return emp_hits[0]

    indexed = [(u, *user_identity_sets(u)) for u in member_list]

    # Priority 1: Exact email match against git_identities or username.
    if clean_email:
        exact_email_hits = [u for u, emails, _ in indexed if clean_email in emails]
        if len(exact_email_hits) == 1:
            return exact_email_hits[0]

    # Priority 2: Exact alias match (author_name or full email or email local-part).
    candidates: list[str] = []
    if clean_email:
        candidates.append(clean_email)
        local = _email_local(clean_email)
        if local:
            candidates.append(local)
    if clean_name:
        candidates.append(clean_name)

    for token in candidates:
        hits = [u for u, _, aliases in indexed if token in aliases]
        if len(hits) == 1:
            return hits[0]

    return None


def match_users_for_authors(
    members: Iterable[User],
    names: Iterable[str | None] = (),
    emails: Iterable[str | None] = (),
) -> list[User]:
    member_list = list(members)
    matched: dict[str, User] = {}
    for email in emails:
        user = match_user_for_author(member_list, None, email)
        if user:
            matched[user.id] = user
    for name in names:
        user = match_user_for_author(member_list, name, None)
        if user:
            matched[user.id] = user
    return list(matched.values())


def issue_belongs_to_user(issue: object, user: User) -> bool:
    author_email = (getattr(issue, "author_email", None) or "").strip().lower()
    author_name = (getattr(issue, "author_name", None) or "").strip().lower()
    if not author_email and not author_name:
        return False
    emails, aliases = user_identity_sets(user)
    if author_email:
        if author_email in emails or author_email in aliases:
            return True
        local = _email_local(author_email)
        if local and local in aliases:
            return True
    if author_name and author_name in aliases:
        return True
    return False


def authors_match_user(authors: Iterable[str], user: User) -> bool:
    _, aliases = user_identity_sets(user)
    for raw in authors:
        clean = (raw or "").strip().lower()
        if not clean:
            continue
        if clean in aliases:
            return True
        local = _email_local(clean)
        if local and local in aliases:
            return True
    return False

import re
from datetime import datetime

from pydantic import Field, field_validator

from app.models.auth import SystemRole, UserStatus
from app.schemas.base import ApiModel

_GIT_IDENTITY_SPLIT_RE = re.compile(r"[,，;\n]+")
_EMPLOYEE_NO_RE = re.compile(r"^[A-Za-z0-9._-]{1,64}$")


def normalize_employee_no(value: str | None) -> str | None:
    if value is None:
        return None
    cleaned = value.strip()
    if not cleaned:
        return None
    if not _EMPLOYEE_NO_RE.match(cleaned):
        raise ValueError("工号只能包含字母、数字或 . _ -")
    return cleaned


def normalize_git_identities(value: str | None) -> str | None:
    if value is None:
        return None
    seen: set[str] = set()
    cleaned: list[str] = []
    for raw in _GIT_IDENTITY_SPLIT_RE.split(value):
        item = raw.strip()
        if not item:
            continue
        key = item.lower()
        if key in seen:
            continue
        seen.add(key)
        cleaned.append(item)
    if not cleaned:
        return None
    joined = ", ".join(cleaned)
    if len(joined) > 500:
        raise ValueError("Git 邮箱/别名总长度不能超过 500 字符")
    return joined


class UserCreate(ApiModel):
    username: str = Field(min_length=3, max_length=80)
    password: str = Field(min_length=8, max_length=128)
    nickname: str | None = Field(default=None, min_length=1, max_length=120)


class LoginRequest(ApiModel):
    identifier: str = Field(min_length=1, max_length=320)
    password: str = Field(min_length=1, max_length=128)


class UserProfileUpdate(ApiModel):
    nickname: str = Field(min_length=1, max_length=120)
    employee_no: str | None = Field(default=None, max_length=64)
    git_identities: str | None = Field(default=None, max_length=500)

    @field_validator("nickname")
    @classmethod
    def normalize_nickname(cls, value: str) -> str:
        normalized = value.strip()
        if not normalized:
            raise ValueError("昵称不能为空")
        return normalized

    @field_validator("employee_no")
    @classmethod
    def validate_employee_no(cls, value: str | None) -> str | None:
        return normalize_employee_no(value)

    @field_validator("git_identities")
    @classmethod
    def validate_git_identities(cls, value: str | None) -> str | None:
        return normalize_git_identities(value)


class UserRead(ApiModel):
    id: str
    username: str
    nickname: str
    employee_no: str | None = None
    git_identities: str | None = None
    avatar_url: str | None
    system_role: SystemRole
    can_create_team: bool
    onboarding_version: int
    status: UserStatus
    created_at: datetime
    last_login_at: datetime | None


class AuthResponse(ApiModel):
    user: UserRead
    is_first_run: bool = False
    guide_note_id: str | None = None
    starter_task_id: str | None = None


class AgentTokenStatus(ApiModel):
    enabled: bool
    created_at: datetime | None = None
    last_used_at: datetime | None = None


class AgentTokenCreated(AgentTokenStatus):
    token: str


class AgentActionRead(ApiModel):
    id: str
    method: str
    path: str
    status_code: int
    resource_type: str | None
    resource_id: str | None
    created_at: datetime


class AdminUserPermissionsUpdate(ApiModel):
    can_create_team: bool


class AdminUserSystemRoleUpdate(ApiModel):
    system_role: SystemRole


class AdminUserGitIdentitiesUpdate(ApiModel):
    employee_no: str | None = Field(default=None, max_length=64)
    git_identities: str | None = Field(default=None, max_length=500)

    @field_validator("employee_no")
    @classmethod
    def validate_employee_no(cls, value: str | None) -> str | None:
        return normalize_employee_no(value)

    @field_validator("git_identities")
    @classmethod
    def validate_git_identities(cls, value: str | None) -> str | None:
        return normalize_git_identities(value)


class PasswordResetRead(ApiModel):
    user_id: str
    initial_password: str

from fastapi import APIRouter

from app.api.routes import sql_validation
from app.api.routes import reviews, admin, agent, attachments, audit, auth, dsh_kb_mirror, dsh_notes, dsh_proxy, dsh_reports, events, folders, health, note_shares, note_templates, notes, notifications, quick_links, resource_relations, search, team_notes, team_tasks, teams, todos


api_router = APIRouter()
api_router.include_router(health.router)
api_router.include_router(events.router)
api_router.include_router(auth.router)
api_router.include_router(agent.router)
api_router.include_router(admin.router)
api_router.include_router(teams.router)
api_router.include_router(team_tasks.router)
api_router.include_router(team_notes.router)
api_router.include_router(todos.router, prefix="/tasks")
# Keep `/todos` as a resource alias for named task transactions and reads.
# Interactive task-field editing has no generic HTTP update route; it is Yjs-only.
api_router.include_router(todos.router, prefix="/todos", include_in_schema=False)
api_router.include_router(quick_links.router)
api_router.include_router(folders.router)
api_router.include_router(note_templates.router)
api_router.include_router(notes.router)
api_router.include_router(search.router)
api_router.include_router(resource_relations.router)
api_router.include_router(note_shares.router)
api_router.include_router(notifications.router)
api_router.include_router(audit.router)
api_router.include_router(attachments.router)
api_router.include_router(dsh_proxy.api_router)
api_router.include_router(dsh_reports.router)
api_router.include_router(dsh_notes.router)
api_router.include_router(dsh_kb_mirror.router)

api_router.include_router(reviews.router)
api_router.include_router(sql_validation.router)

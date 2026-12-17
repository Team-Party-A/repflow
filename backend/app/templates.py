from typing import Annotated
from uuid import UUID

from fastapi import APIRouter, Query, Request, Response
from sqlalchemy import select
from sqlalchemy.dialects.postgresql import insert
from sqlalchemy.ext.asyncio import AsyncSession

from app.auth import DatabaseSession, authenticated_user_id
from app.errors import APIError
from app.models import TrainingTemplate
from app.template_schemas import TemplateInput
from app.workout_schemas import ClientId, UtcTime, utc_text

router = APIRouter(prefix="/api/v1/templates")


def render(template: TrainingTemplate) -> dict:
    return {
        "template_id": str(template.template_id),
        "name": template.name,
        "targets": template.targets,
        "updated_at": utc_text(template.updated_at),
    }


def not_found() -> APIError:
    return APIError(404, "NOT_FOUND", "模板不存在或无权访问")


async def create_or_lock(
    session: AsyncSession, template_id: UUID, user_id: UUID, values: dict
) -> tuple[TrainingTemplate, bool]:
    # 先用主键协调首次创建，再在新语句快照中锁行；并发写同一 ID 时串行化。
    created = await session.scalar(
        insert(TrainingTemplate)
        .values(template_id=template_id, user_id=user_id, **values)
        .on_conflict_do_nothing(index_elements=[TrainingTemplate.template_id])
        .returning(TrainingTemplate.template_id)
    )
    template = await session.scalar(
        select(TrainingTemplate)
        .where(TrainingTemplate.template_id == template_id)
        .with_for_update()
    )
    if template.user_id != user_id:
        raise not_found()
    return template, created is not None


@router.get("")
async def list_templates(request: Request, session: DatabaseSession):
    async with session.begin():
        user_id = await authenticated_user_id(request, session)
        rows = await session.scalars(
            select(TrainingTemplate)
            .where(TrainingTemplate.user_id == user_id, ~TrainingTemplate.is_deleted)
            .order_by(TrainingTemplate.name, TrainingTemplate.template_id)
        )
        items = [render(row) for row in rows]
    return {"items": items}


@router.get("/{template_id}")
async def get_template(
    template_id: ClientId, request: Request, session: DatabaseSession
):
    async with session.begin():
        user_id = await authenticated_user_id(request, session)
        template = await session.scalar(
            select(TrainingTemplate).where(
                TrainingTemplate.template_id == template_id,
                TrainingTemplate.user_id == user_id,
                ~TrainingTemplate.is_deleted,
            )
        )
        if template is None:
            raise not_found()
        result = render(template)
    return result


@router.put("/{template_id}")
async def put_template(
    template_id: ClientId,
    payload: TemplateInput,
    request: Request,
    response: Response,
    session: DatabaseSession,
):
    content = {
        "name": payload.name,
        "targets": [target.model_dump() for target in payload.targets],
        "updated_at": payload.updated_at,
    }
    async with session.begin():
        user_id = await authenticated_user_id(request, session)
        template, created = await create_or_lock(
            session, template_id, user_id, dict(content, is_deleted=False)
        )
        if created:
            response.status_code = 201
        elif template.updated_at >= payload.updated_at:
            if template.is_deleted:
                raise APIError(409, "TEMPLATE_DELETED", "模板已删除")
        else:
            # 整体替换；删除标记在这里被覆盖即视为重新创建。
            template.is_deleted = False
            for name, value in content.items():
                setattr(template, name, value)
        result = render(template)
    return result


@router.delete("/{template_id}", status_code=204)
async def delete_template(
    template_id: ClientId,
    deleted_at: Annotated[UtcTime, Query()],
    request: Request,
    session: DatabaseSession,
):
    async with session.begin():
        user_id = await authenticated_user_id(request, session)
        template, created = await create_or_lock(
            session,
            template_id,
            user_id,
            {
                "is_deleted": True,
                "name": None,
                "targets": None,
                "updated_at": deleted_at,
            },
        )
        if not created and deleted_at > template.updated_at:
            template.is_deleted = True
            template.name = None
            template.targets = None
            template.updated_at = deleted_at
    return Response(status_code=204)

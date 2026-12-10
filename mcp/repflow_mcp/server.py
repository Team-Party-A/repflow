"""RepFlow stdio MCP server。stdout 被 MCP 协议占用，日志只写 stderr。"""

import logging
import re
import sys
import uuid
from typing import Annotated, Any

from mcp.server.fastmcp import FastMCP
from pydantic import Field

from . import analysis, templates
from .catalog import BY_ID, EXERCISES, LOAD_MEANINGS, MUSCLE_NAMES
from .client import ApiError, Config, RepFlowClient, ToolFailure

logger = logging.getLogger(__name__)

mcp = FastMCP(
    "repflow",
    instructions=(
        "查询用户的 RepFlow 训练与饮食数据，并读写训练模板。重量一律用 kg，日期一律用 "
        "YYYY-MM-DD（按用户本地时区的日历日，区间含首尾两天）。动作用稳定的 exercise_id 标识，"
        "不确定时先调用 list_exercises。创建或修改模板前先 list_templates / get_template 看现状。"
    ),
)

_client: RepFlowClient | None = None

StartDate = Annotated[
    str, Field(description="起始日期（含），YYYY-MM-DD，用户本地日期")
]
EndDate = Annotated[str, Field(description="结束日期（含），YYYY-MM-DD，用户本地日期")]
ExerciseId = Annotated[
    str, Field(description="动作 id，如 bench_press，见 list_exercises")
]
TemplateId = Annotated[
    str, Field(description="模板 UUID，来自 list_templates 或 create_template")
]
TemplateName = Annotated[str, Field(description="模板名称，1–100 个字符，不能全是空白")]
Targets = Annotated[
    list[templates.TargetInput],
    Field(
        description="有序动作目标列表（1–50 项），顺序即训练时的动作顺序，同一动作可重复出现"
    ),
]

_UUID_V4 = re.compile(
    r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"
)


def get_client() -> RepFlowClient:
    global _client
    if _client is None:
        _client = RepFlowClient(Config.from_env())
    return _client


def _parse_id(value: str, label: str) -> str:
    normalized = value.strip().lower() if isinstance(value, str) else ""
    if not _UUID_V4.match(normalized):
        raise ToolFailure(
            f"{label} 必须是 UUID（形如 xxxxxxxx-xxxx-4xxx-xxxx-xxxxxxxxxxxx），收到：{value!r}"
        )
    return normalized


def _check_exercise(exercise_id: str) -> None:
    if exercise_id not in BY_ID:
        raise ToolFailure(
            f"未知动作 id {exercise_id!r}，请先调用 list_exercises 取得合法 id："
            + "、".join(BY_ID)
        )


def _range_workouts(
    client: RepFlowClient, start_date: str, end_date: str
) -> list[dict]:
    start, end = analysis.parse_date_range(start_date, end_date)
    started_from, started_before = analysis.utc_bounds(
        start, end, client.config.time_zone
    )
    return list(client.iter_workouts(started_from, started_before))


@mcp.tool()
def list_workouts(start_date: StartDate, end_date: EndDate) -> dict[str, Any]:
    """列出日期区间内的训练概要，最新的在前。

    每条含 workout_id、started_at / ended_at（用户本地时间，带偏移；ended_at 可能为 null）、
    set_count、total_reps、total_volume_kg（Σ 重量×次数，重量未填按 0）、exercises（动作中文名）。
    想看某次训练每一组的明细，用返回的 workout_id 调用 get_workout。
    """
    client = get_client()
    tz = client.config.time_zone
    workouts = _range_workouts(client, start_date, end_date)
    return {
        "time_zone": tz.key,
        "start_date": start_date,
        "end_date": end_date,
        "count": len(workouts),
        "workouts": [analysis.summarize_workout(w, tz) for w in workouts],
    }


@mcp.tool()
def get_workout(
    workout_id: Annotated[
        str, Field(description="训练 UUID，来自 list_workouts / exercise_history")
    ],
) -> dict[str, Any]:
    """读取单次训练的逐组明细。

    sets 按训练内顺序给出，每组含 exercise_id、exercise_name、reps（最终次数）、
    weight_kg（未填写为 null，0 表示明确填了零）、source（automatic 手表自动计次 / manual 手动记录）。
    weight_kg 的含义因动作而异（单只哑铃 / 杠铃总重 / 自重外额外负重），见 list_exercises。
    """
    workout_id = _parse_id(workout_id, "workout_id")
    client = get_client()
    tz = client.config.time_zone
    # 契约没有单条读取接口，只能翻列表找
    for workout in client.iter_workouts():
        if workout["workout_id"] == workout_id:
            return {
                **analysis.describe_workout(workout, tz),
                "recorded_time_zone": workout["time_zone"],
            }
    raise ToolFailure(
        f"没有找到训练 {workout_id}（只能查到已同步到后端、未删除的训练）"
    )


@mcp.tool()
def workout_stats(
    start_date: StartDate,
    end_date: EndDate,
    group_by: Annotated[
        str,
        Field(
            description="聚合方式：none（只给总计）、exercise（按动作）、muscle（按肌群）"
        ),
    ] = "none",
) -> dict[str, Any]:
    """统计日期区间内的训练：训练次数、组数、总次数、总重量 kg（Σ 重量×次数，重量未填按 0）。

    group_by=exercise 时每个动作一行，按组数降序；group_by=muscle 时给胸、背、肩、手臂、腿、核心
    六个肌群（没练到的为 0）。肌群规则同 App：动作的主要肌群计全量、次要肌群计一半（组数、次数、
    总重量都折半，所以可能出现 x.5），因此各肌群相加会大于 total。
    """
    client = get_client()
    tz = client.config.time_zone
    stats = analysis.workout_stats(
        _range_workouts(client, start_date, end_date), group_by
    )
    return {
        "time_zone": tz.key,
        "start_date": start_date,
        "end_date": end_date,
        **stats,
    }


@mcp.tool()
def exercise_history(
    exercise_id: ExerciseId,
    limit: Annotated[int, Field(description="返回最近多少次训练，1–100，默认 20")] = 20,
) -> dict[str, Any]:
    """某个动作最近若干次训练里的每组记录，最新的在前。

    limit 指训练次数而不是组数；每次训练里该动作的所有组都会给出（reps、weight_kg、source）。
    """
    _check_exercise(exercise_id)
    if not 1 <= limit <= 100:
        raise ToolFailure(f"limit 需在 1–100 之间，收到：{limit}")
    client = get_client()
    tz = client.config.time_zone
    history = []
    for workout in client.iter_workouts():
        sets = [s for s in workout["sets"] if s["exercise_id"] == exercise_id]
        if not sets:
            continue
        history.append(
            {
                "workout_id": workout["workout_id"],
                "started_at": analysis.to_local(workout["started_at"], tz),
                "sets": [analysis.describe_set(s) for s in sets],
            }
        )
        if len(history) >= limit:
            break
    return {
        "exercise_id": exercise_id,
        "exercise_name": BY_ID[exercise_id].name,
        "time_zone": tz.key,
        "workouts": history,
    }


@mcp.tool()
def personal_records(
    exercise_id: Annotated[
        str | None, Field(description="只看某个动作；不填则返回所有练过的动作")
    ] = None,
) -> dict[str, Any]:
    """每个动作的个人纪录，基于全部已同步的训练。

    max_weight：最大重量（同重量取次数多的）及当时次数；max_reps：单组最多次数及当时重量；
    max_volume：单组最大容量（重量×次数，kg）。同值时取最早达成的一次；date 为用户本地日期。
    没填过重量的动作 max_weight / max_volume 为 null。
    """
    if exercise_id is not None:
        _check_exercise(exercise_id)
    client = get_client()
    tz = client.config.time_zone
    workouts = list(client.iter_workouts())
    return {
        "time_zone": tz.key,
        "records": analysis.personal_records(workouts, tz, exercise_id),
    }


@mcp.tool()
def list_exercises() -> dict[str, Any]:
    """列出全部 22 个动作：exercise_id、中文名、主要/次要肌群、weight_kg 的含义。

    创建模板或按动作查询前用它确认 exercise_id。肌群 id 与中文名见 muscles。
    """
    return {
        "muscles": MUSCLE_NAMES,
        "exercises": [
            {
                "exercise_id": e.id,
                "name": e.name,
                "primary_muscles": list(e.primary),
                "secondary_muscles": list(e.secondary),
                "weight_kg_means": LOAD_MEANINGS[e.load],
            }
            for e in EXERCISES
        ],
    }


@mcp.tool()
def list_meals(start_date: StartDate, end_date: EndDate) -> dict[str, Any]:
    """逐天列出饮食记录，区间最多 31 天（含首尾）。

    每天给出 meals（每餐 eaten_at 本地时间、食物名称/做法/克数/来源、该餐营养合计）和当日合计 totals。
    营养字段为 carbs_g、protein_g、fat_g（克）与 energy_kcal；null 表示有食物缺少该项数据（待补），
    不是 0。来源 source：verified 已核实、ai_estimate AI 估算、private 用户自建、unmatched 未匹配。
    """
    start, end = analysis.parse_date_range(start_date, end_date)
    day_count = (end - start).days + 1
    if day_count > analysis.MAX_MEAL_DAYS:
        raise ToolFailure(
            f"区间共 {day_count} 天，超过上限 {analysis.MAX_MEAL_DAYS} 天，请缩小范围或分多次查询"
        )
    client = get_client()
    tz = client.config.time_zone
    days = []
    for day in analysis.iter_days(start, end):
        _, body = client.request(
            "GET",
            "/nutrition/meals",
            params={"date": day.isoformat(), "timezone": tz.key},
        )
        days.append(
            {
                "date": day.isoformat(),
                "meals": [analysis.describe_meal(m, tz) for m in body["meals"]],
                "totals": body["totals"],
            }
        )
    return {"time_zone": tz.key, "days": days}


@mcp.tool()
def list_templates() -> dict[str, Any]:
    """列出用户全部训练模板（按名称排序）。

    每个模板含 template_id、name、updated_at 和有序的 targets（exercise_id、exercise_name、
    sets 组数、reps 每组次数、weight_kg 目标重量，未设定为 null）。
    """
    _, body = get_client().request("GET", "/templates")
    return {"templates": [templates.describe_template(t) for t in body["items"]]}


@mcp.tool()
def get_template(template_id: TemplateId) -> dict[str, Any]:
    """读取单个训练模板的完整内容。模板不存在或已删除时报错。"""
    template_id = _parse_id(template_id, "template_id")
    _, body = get_client().request("GET", f"/templates/{template_id}")
    return templates.describe_template(body)


@mcp.tool()
def create_template(name: TemplateName, targets: Targets) -> dict[str, Any]:
    """新建训练模板，返回新模板（含服务端接受的 template_id）。

    targets 每项：exercise_id（见 list_exercises）、sets（1–100）、reps（1–9999）、
    可选 weight_kg（0–1000，单位 kg，可小数；不填表示未设定）。
    不会检查重名：已存在同名模板时仍会新建一个，要改已有模板请用 replace_template。
    """
    payload = templates.build_payload(name, targets, templates.now_utc_millis())
    template_id = str(uuid.uuid4())
    _, body = get_client().request("PUT", f"/templates/{template_id}", json=payload)
    return {"template": templates.describe_template(body)}


@mcp.tool()
def replace_template(
    template_id: TemplateId, name: TemplateName, targets: Targets
) -> dict[str, Any]:
    """整体替换已有模板的名称和全部目标（不是局部修改：没写进 targets 的动作会被删掉）。

    建议先 get_template 取得现有内容，在其基础上改完再整体提交。采用「最后写入为准」：
    若后端已有更晚的版本（例如用户刚在手机上改过），本次不会覆盖，返回 applied=false 和后端
    当前内容，此时应把当前内容展示给用户，由用户决定是否基于它重新修改。
    模板不存在或已在手机上删除时报错，不会重新创建。
    """
    template_id = _parse_id(template_id, "template_id")
    submitted_at = templates.now_utc_millis()
    payload = templates.build_payload(name, targets, submitted_at)
    client = get_client()
    # PUT 对不存在的 id 会新建，先读一次，避免写错 id 或复活已删除的模板
    try:
        client.request("GET", f"/templates/{template_id}")
    except ApiError as exc:
        if exc.status == 404:
            raise ToolFailure(
                f"模板 {template_id} 不存在、已被删除或不属于当前账号，未写入。"
                "要新建请用 create_template。"
            ) from exc
        raise
    try:
        _, body = client.request("PUT", f"/templates/{template_id}", json=payload)
    except ApiError as exc:
        if exc.code == "TEMPLATE_DELETED":
            raise ToolFailure(
                f"模板 {template_id} 已在手机上删除，后端保持删除状态，未写入。"
                "如仍需要这些内容，请用 create_template 新建。"
            ) from exc
        raise
    applied = analysis.parse_utc(body["updated_at"]) == analysis.parse_utc(submitted_at)
    result: dict[str, Any] = {
        "applied": applied,
        "template": templates.describe_template(body),
    }
    if not applied:
        result["message"] = "后端已有更新的版本，未覆盖。template 是后端当前内容。"
    return result


def main() -> None:
    logging.basicConfig(
        stream=sys.stderr,
        level=logging.INFO,
        format="%(asctime)s %(name)s %(levelname)s %(message)s",
    )
    # httpx 默认在 INFO 级别记录每个请求的完整 URL，没必要
    logging.getLogger("httpx").setLevel(logging.WARNING)
    mcp.run()


if __name__ == "__main__":
    main()

"""在负责人自己的终端运行。仅输出选中的两次训练；密码和会话令牌不写入文件。"""

import argparse
import getpass
import json
import plistlib
import sys
from datetime import datetime, time, timedelta, timezone
from urllib.error import HTTPError, URLError
from urllib.parse import urlencode, urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
from zoneinfo import ZoneInfo


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def request(client, base, route, *, token=None, payload=None, method="GET"):
    headers = {"Accept": "application/json"}
    data = None
    if payload is not None:
        data = json.dumps(payload).encode()
        headers["Content-Type"] = "application/json"
    if token:
        headers["Authorization"] = "Bearer " + token
    req = Request(base + "/api/v1/" + route, data=data, headers=headers, method=method)
    with client.open(req, timeout=20) as response:
        body = response.read()
    return json.loads(body) if body else None


def select_record(items, label):
    while True:
        entered = input(f"{label}的列表序号（留空退出）：").strip()
        if not entered:
            raise SystemExit("未选择两条记录，本次核对未完成")
        if entered.isdecimal() and 1 <= int(entered) <= len(items):
            return items[int(entered) - 1]


def evidence(item):
    return {
        "workout_id": item["workout_id"],
        "started_at": item["started_at"],
        "当地开始时间": datetime.fromisoformat(item["started_at"].replace("Z", "+00:00"))
        .astimezone(ZoneInfo(item["time_zone"])).isoformat(),
        "sets": [
            {key: group[key] for key in ("exercise_id", "record_source", "estimated_rep_count", "final_rep_count")}
            for group in item["sets"]
        ],
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plist", help="已安装发布包对应的 RepFlow.app/Info.plist")
    parser.add_argument("--date", help="设备当地日期 YYYY-MM-DD，默认上海今天")
    args = parser.parse_args()
    with open(args.plist, "rb") as stream:
        base = plistlib.load(stream)["RepFlowAPIBaseURL"].rstrip("/")
    url = urlsplit(base)
    if url.scheme != "https" or not url.hostname or url.username or url.password or url.path or url.query or url.fragment:
        raise ValueError("构建中的后端地址不是 HTTPS 根地址")
    zone = ZoneInfo("Asia/Shanghai")
    day = datetime.strptime(args.date, "%Y-%m-%d").date() if args.date else datetime.now(zone).date()
    start = datetime.combine(day, time.min, zone)
    def utc(value):
        return value.astimezone(timezone.utc).isoformat(timespec="milliseconds").replace("+00:00", "Z")
    query = {"started_from": utc(start), "started_before": utc(start + timedelta(days=1)), "limit": 100}
    client = build_opener(NoRedirect())
    print(f"查询 {day}（上海时间），后端：{url.netloc}")
    account = input("演示账号：").strip()
    token = request(client, base, "auth/login", method="POST",
                    payload={"username": account, "password": getpass.getpass("密码：")})["access_token"]
    try:
        items = []
        while True:
            page = request(client, base, "workouts?" + urlencode(query), token=token)
            items.extend(page["items"])
            if not page["next_cursor"]:
                break
            query["cursor"] = page["next_cursor"]
        if len(items) < 2:
            raise SystemExit("当天少于两次有效训练，请检查账号、日期及手机同步状态")
        for index, item in enumerate(items, 1):
            row = evidence(item)
            print(index, row["当地开始时间"], ", ".join(
                f'{s["exercise_id"]} × {s["final_rep_count"]} ({s["record_source"]})' for s in row["sets"]))
        manual = select_record(items, "手机手动训练")
        watch = select_record(items, "手表训练")
        if manual["workout_id"] == watch["workout_id"] or not all(
            s["record_source"] == "manual" for s in manual["sets"]
        ) or not any(s["record_source"] == "automatic" for s in watch["sets"]):
            raise SystemExit("记录选择与两条走查路径不符，请按手机详情重新核对")
        print(json.dumps({"手机手动": evidence(manual), "手表": evidence(watch)}, ensure_ascii=False, indent=2))
    finally:
        request(client, base, "auth/logout", token=token, method="POST")


if __name__ == "__main__":
    try:
        main()
    except HTTPError as exc:
        sys.exit(f"接口返回 HTTP {exc.code}，请检查账号、日期或服务状态")
    except (URLError, OSError, ValueError, KeyError) as exc:
        sys.exit(f"核对未完成：{exc}")

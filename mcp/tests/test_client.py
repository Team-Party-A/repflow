import httpx
import pytest

from repflow_mcp.client import ApiError, Config, ConfigError, RepFlowClient

from .conftest import PASSWORD, make_set, make_workout

ENV = {
    "REPFLOW_API_BASE_URL": "https://repflow.test/",
    "REPFLOW_USERNAME": "tester",
    "REPFLOW_PASSWORD": "pw",
}


def test_config_defaults_time_zone():
    config = Config.from_env(ENV)
    assert config.base_url == "https://repflow.test"
    assert config.time_zone.key == "Asia/Shanghai"


def test_config_reports_all_missing_vars_in_chinese():
    with pytest.raises(ConfigError) as info:
        Config.from_env({})
    for name in ("REPFLOW_API_BASE_URL", "REPFLOW_USERNAME", "REPFLOW_PASSWORD"):
        assert name in str(info.value)


@pytest.mark.parametrize(
    ("overrides", "fragment"),
    [
        ({"REPFLOW_API_BASE_URL": "http://repflow.test"}, "https"),
        ({"REPFLOW_API_BASE_URL": "https://repflow.test/api/v1"}, "路径"),
        ({"REPFLOW_TIME_ZONE": "Mars/Base"}, "时区"),
    ],
)
def test_config_rejects_bad_values(overrides, fragment):
    with pytest.raises(ConfigError, match=fragment):
        Config.from_env({**ENV, **overrides})


def test_config_allows_plain_http_on_loopback_only():
    Config.from_env({**ENV, "REPFLOW_API_BASE_URL": "http://127.0.0.1:8000"})


def test_logs_in_once_and_reuses_token(client, backend):
    client.request("GET", "/templates")
    client.request("GET", "/templates")
    assert backend.logins == 1


def test_relogin_once_after_401(client, backend):
    client.request("GET", "/templates")
    backend.revoke_token()
    client.request("GET", "/templates")
    assert backend.logins == 2
    # 请求序列：login, GET, GET(401), login, GET
    assert [r.url.path for r in backend.requests].count("/api/v1/templates") == 3


def test_persistent_401_retries_only_once(client, backend):
    backend.reject_all = True
    with pytest.raises(ApiError) as info:
        client.request("GET", "/templates")
    assert info.value.status == 401
    # login, GET(401), login, GET(401)，之后放弃
    assert [r.url.path.rsplit("/", 1)[-1] for r in backend.requests] == [
        "login",
        "templates",
        "login",
        "templates",
    ]


def test_login_failure_hides_password(config, backend):
    wrong = Config(config.base_url, config.username, "wrong-password", config.time_zone)
    client = RepFlowClient(wrong, transport=httpx.MockTransport(backend))
    with pytest.raises(ApiError) as info:
        client.request("GET", "/templates")
    assert info.value.code == "INVALID_CREDENTIALS"
    assert "wrong-password" not in str(info.value) and PASSWORD not in str(info.value)
    assert (
        len(backend.requests) == 1
    )  # 登录失败不重试，也不会带着空 token 去请求业务接口


def test_network_error_is_reported_without_crash(config):
    def boom(request):
        raise httpx.ConnectError("refused")

    client = RepFlowClient(config, transport=httpx.MockTransport(boom))
    with pytest.raises(ApiError, match="无法连接后端") as info:
        client.request("GET", "/templates")
    assert info.value.status is None


def test_non_contract_error_body_is_not_echoed(client, backend):
    client.request("GET", "/templates")
    backend.forced[("GET", "/templates")] = (502, {"html": "<secret internals>"})
    with pytest.raises(ApiError) as info:
        client.request("GET", "/templates")
    assert info.value.status == 502
    assert "secret" not in str(info.value)


def test_iter_workouts_follows_cursor_across_pages(client, backend):
    backend.page_size = 2
    backend.workouts = [
        make_workout(f"w{i}", f"2026-12-0{i}T10:00:00Z", [make_set("dips", 5, 0)])
        for i in range(1, 6)
    ]
    ids = [w["workout_id"] for w in client.iter_workouts()]
    assert ids == ["w5", "w4", "w3", "w2", "w1"]
    assert len(backend.calls("GET", "/workouts")) == 3


def test_iter_workouts_passes_bounds_on_every_page(client, backend):
    backend.page_size = 1
    backend.workouts = [
        make_workout(f"w{i}", f"2026-12-0{i}T10:00:00Z", [make_set("dips", 5, 0)])
        for i in range(1, 6)
    ]
    ids = [
        w["workout_id"]
        for w in client.iter_workouts("2026-12-02T00:00:00Z", "2026-12-04T00:00:00Z")
    ]
    assert ids == ["w3", "w2"]
    for request in backend.calls("GET", "/workouts"):
        assert request.url.params["started_from"] == "2026-12-02T00:00:00Z"
        assert request.url.params["started_before"] == "2026-12-04T00:00:00Z"

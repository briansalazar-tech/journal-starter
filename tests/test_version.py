import pytest
from httpx import ASGITransport, AsyncClient

from api.main import app

SHA = "0123456789abcdef0123456789abcdef01234567"


@pytest.mark.no_db
class TestVersion:
    async def get_version(self):
        async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as client:
            return await client.get("/version")

    async def test_reports_build_commit(self, monkeypatch):
        monkeypatch.setenv("GIT_COMMIT", SHA)
        response = await self.get_version()
        assert response.status_code == 200
        assert response.json() == {"commit": SHA}

    @pytest.mark.parametrize("value", [None, ""])
    async def test_reports_unknown_without_build_commit(self, monkeypatch, value):
        if value is None:
            monkeypatch.delenv("GIT_COMMIT", raising=False)
        else:
            monkeypatch.setenv("GIT_COMMIT", value)
        response = await self.get_version()
        assert response.json() == {"commit": "unknown"}

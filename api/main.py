import logging
from collections.abc import AsyncGenerator
from contextlib import asynccontextmanager

from fastapi import FastAPI

from api.config import get_settings
from api.logging_config import configure_logging
from api.repositories.postgres_repository import PostgresDB
from api.routers.journal_router import router as journal_router
from api.routers.version_router import router as version_router
from api.telemetry import configure_telemetry, start_telemetry

logger = logging.getLogger(__name__)


@asynccontextmanager
async def lifespan(app: FastAPI) -> AsyncGenerator[None]:
    configure_logging()
    settings = get_settings()
    start_telemetry(settings)
    async with PostgresDB(settings.database_url) as database:
        app.state.database = database
        try:
            # TODO (Task 3): Log API readiness at INFO after the database is ready.
            logger.info("Database is ready")
            yield
        finally:
            # TODO (Task 3): Log API shutdown at INFO during cleanup.
            logger.info("API shuting down")
            del app.state.database


app = FastAPI(
    title="Journal API",
    description="A simple journal API for tracking daily work, struggles, and intentions",
    lifespan=lifespan,
)
configure_telemetry(app=app)
app.include_router(journal_router)
app.include_router(version_router)

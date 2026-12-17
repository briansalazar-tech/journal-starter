import logging

import pytest

from api.telemetry import quiet_azure_sdk_logging


@pytest.mark.no_db
def test_azure_sdk_info_logs_are_hidden(caplog):
    quiet_azure_sdk_logging()
    with caplog.at_level(logging.INFO):
        logging.getLogger("azure.core.pipeline.policies.http_logging_policy").info("Request URL")
        logging.getLogger("azure.monitor.opentelemetry.exporter").warning("Retrying upload")
        logging.getLogger("api.routers.journal_router").info("Entry created")
    messages = [record.getMessage() for record in caplog.records]
    assert "Request URL" not in messages
    assert "Retrying upload" in messages
    assert "Entry created" in messages

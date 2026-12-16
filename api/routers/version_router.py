import os

from fastapi import APIRouter
from pydantic import BaseModel

router = APIRouter(tags=["meta"])

# Set by the Dockerfile from the GIT_COMMIT build argument, so the value is the
# commit the image was built from, not whatever is newest on GitHub. An old Pod
# therefore keeps reporting its old commit, which is what makes a stale rollout
# visible.
COMMIT_ENV_VAR = "GIT_COMMIT"
UNKNOWN_COMMIT = "unknown"


class VersionResponse(BaseModel):
    commit: str


@router.get("/version", response_model=VersionResponse)
async def get_version() -> VersionResponse:
    """Report the git commit this build of the API was made from."""
    return VersionResponse(commit=os.environ.get(COMMIT_ENV_VAR) or UNKNOWN_COMMIT)

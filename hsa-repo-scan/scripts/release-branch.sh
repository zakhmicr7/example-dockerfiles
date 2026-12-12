#!/usr/bin/env bash

function print_err(){
    local_cmd_status=$1
    local_cmd_msg=$2
    if [ "$local_cmd_status" != 0 ]; then
        echo "ERROR: Line $LINENO: $local_cmd_msg. Exiting..."
        exit 1
    fi
}

function check_empty_output(){
    local_cmd_name=$1
    local_message=$2
    if [ -z "${local_cmd_name}" ]; then
        echo "ERROR: Line $LINENO: $local_message. Exiting..."
        exit 1
    fi
}

function check_branch_name(){
    local_branch_name=$1
    git_branch=$(git branch | grep "*" | awk '{print $2}')
    if [ ! "${local_branch_name}" = "${git_branch}" ]; then
        echo "ERROR: Line $LINENO: Expected branch $1 however found $git_branch checked out. Exiting..."
        exit 1
    else
        echo "INFO: Expected checked out branch confirmed: $1."
    fi
}

function check_file_present(){
     local_file=$1
     if [ ! -f "$local_file" ]; then
        echo "ERROR: Line $LINENO: File $local_file not found. Exiting..."
        exit 1
     fi
}

set -e

git fetch --unshallow
git fetch --all
git fetch origin refs/heads/develop; git checkout develop && git branch
check_branch_name "develop"

echo "INFO: Checking for Not Merged Hot Fixes in Develop."
PROJFILE="jira-projects.txt"
check_file_present $PROJFILE
PROJECTS=$(<$PROJFILE)
git log --remotes=origin/release/* --pretty=oneline --abbrev-commit | grep -iE "\[(${PROJECTS})-[0-9]+]:" -o | sort | uniq > release.txt
git log --remotes=origin/[d]evelop --pretty=oneline --abbrev-commit | grep -iE "\[(${PROJECTS})-[0-9]+]:" -o | sort | uniq > develop.txt

NOT_MERGED=$(comm -23 release.txt develop.txt)
if [ ! -z "$NOT_MERGED" ]
then
    echo "ERROR: There are jira issues in hsa release branches that are not reflected in develop."
fi

export SHA=$(git rev-parse HEAD)
export VERSION_FILE=build.properties

major=$(cat ${VERSION_FILE} | grep 'build.major=' | sed -e 's: *build.major=::g')
minor=$(cat ${VERSION_FILE} | grep 'build.minor=' | sed -e 's: *build.minor=::g')
patch=$(cat ${VERSION_FILE} | grep 'build.patch=' | sed -e 's: *build.patch=::g')

echo "INFO: Current major.minor.patch-${major}.${minor}.${patch}"

echo "INFO: Release Type: $RELEASE_TYPE"
case $RELEASE_TYPE in
    major)
    echo "INFO: Incrementing major version."
    newMajor=$(($major+1))
    newMinor=0
    newPatch=0
    ;;
    minor)
    echo "INFO: Incrementing minor version."
    newMajor=$major
    newMinor=$(($minor + 1))
    newPatch=0
    ;;
    patch)
    echo "INFO: Incrementing patch version."
    newMajor=$major
    newMinor=$minor
    newPatch=$(($patch + 1))
    ;;
    *)
    echo "ERROR: Invalid Release Type. Release type can be [major,minor,patch]. Exiting..."
    exit 1
    ;;
esac

export VERSION=${major}.${minor}.${patch}
export NEW_VERSION=${newMajor}.${newMinor}.${newPatch}
export NEW_BRANCH="release/${newMajor}.${newMinor}.x"

echo "INFO: New version ${NEW_VERSION}"

sed -i "s:build.major=${major}:build.major=${newMajor}:g" ${VERSION_FILE}
sed -i "s:build.minor=${minor}:build.minor=${newMinor}:g" ${VERSION_FILE}
sed -i "s:build.patch=${patch}:build.patch=${newPatch}:g" ${VERSION_FILE}

git add ${VERSION_FILE}
git commit -m "Branching to ${NEW_BRANCH}. New version ${NEW_VERSION}"
git push origin develop

echo "INFO: Creating branch ${NEW_BRANCH}"
git checkout ${SHA}
git checkout -b ${NEW_BRANCH}

sed -i "s:build.major=${major}:build.major=${newMajor}:g" ${VERSION_FILE}
sed -i "s:build.minor=${minor}:build.minor=${newMinor}:g" ${VERSION_FILE}
sed -i "s:build.patch=${patch}:build.patch=${newPatch}:g" ${VERSION_FILE}

git add ${VERSION_FILE}
git commit --allow-empty -m "Set the proper version for branch ${NEW_BRANCH}"
git push origin ${NEW_BRANCH}

# TODO: replace with actual HSA pipeline webhook URLs when pipelines are created
echo "INFO: Triggering publish build pipeline for HSA Repo Scan"
curl -X POST \
  -H 'content-type: application/json' \
  --url 'TODO_HSA_REPO_SCAN_WEBHOOK_URL' \
  -d '{"branch":"'${NEW_BRANCH}'", "tag":"'${NEW_VERSION}'"}'

echo "INFO: Notify in slack channel"
curl --location 'TODO_HSA_SLACK_WEBHOOK_URL' \
--header 'Content-Type: application/json' \
--data '{
    "channel": "hsa-qa",
    "username": "HSA Repo Scan Plugin",
    "blocks": [
		{
			"type": "section",
			"text": {
				"type": "mrkdwn",
				"text": "New branch for release"
			}
		},
		{
			"type": "section",
			"fields": [
				{
					"type": "mrkdwn",
					"text": "*Branch:* '${NEW_BRANCH}'"
				},
				{
					"type": "mrkdwn",
					"text": "*HSA Repo Scan Build Tag:* '${NEW_VERSION}'"
        }
			]
		}
	],
    "icon_emoji": ":hsa:"
}'

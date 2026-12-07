# opentrons_app_bundle.bbclass: Install python applications described by
# various package managers as directories in /opt (or anywhere, really)

CARGO_DISABLE_BITBAKE_VENDORING := "1"

inherit setuptools3-base cargo python_pyo3

DEPENDS += "python3 python3-native python3-pip-native python3-micropipenv-native python3-maturin-native "
RDEPENDS:${PN} += " python3 python3-modules"

# directory for version file output
SYSROOT_DIRS += "/opentrons_versions"

# Whether pipenv, poetry, or uv is the appropriate underlying dependency manager
# parse
OPENTRONS_APP_BUNDLE_PACKAGE_SOURCE ??= "pipenv"
# If using uv, this is the dependency group that should be used
OPENTRONS_APP_BUNDLE_DEPENDENCY_GROUP ??= "robot"

# This should contain a list of python dependencies that should not be
# installed in the separate directory.  This should be done for packages
# that have significant native code extensions that need special handling
# in openembedded's build system, like numpy. These packages should be
# marked by the recipe as dependencies separately, and their versions will
# have to be handled manually at that level.
OPENTRONS_APP_BUNDLE_USE_GLOBAL ??= ""
# Add extra packages that might not be captured by the project's lockfile (for the
# same reason behind OPENTRONS_APP_BUNDLE_USE_GLOBAL) and should be injected
# into the requirements
OPENTRONS_APP_BUNDLE_EXTRAS ??= ""
# This is where the root of the project (i.e. the directory of the Pipfile or
# pyproject.toml) is
OPENTRONS_APP_BUNDLE_PROJECT_ROOT ??= "${S}"
# The install directory on the target
OPENTRONS_APP_BUNDLE_DIR ??= "/opt/${PN}"
# The version of pipenv with which the current lockfiles were generated
# does not capture certain transitive dependencies. When we use micropipenv
# to generate a pip requirements file from a lockfile, it will (unless we
# ask it not to) add the hashes from the lockfile. If the transitive
# dependencies aren't _in_ the lockfile, they won't be in the requirements,
# and pip will install them at runtime, but they won't have hashes or pinned
# versions, and since pip either installs everything in hashes mode or nothing
# in hashes mode, it breaks install.
# Until any given subproject's Pipfile.lock is regenerated with a modern Pipenv
# (the current version counts) the problem will continue, and recipes using
# those lockfiles should set this to "yes".
OPENTRONS_APP_BUNDLE_STRIP_HASHES ??= "no"
OPENTRONS_APP_BUNDLE_SOURCE_VENV := "${B}/build-venv"

# Extra environment args to pass to pip when building local packages
OPENTRONS_APP_BUNDLE_EXTRA_PIP_ENVARGS_LOCAL ??= ""

# Shared pip download/wheel cache (CI sets /volumes/cache/pip). Used under flock for
# host buildenv installs and as a merge target after each recipe's private cache.
# Parallel do_compile must not write this directory concurrently (pip lock contention).
PIP_CACHE_DIR ??= ""

# Host pip tooling tree shared across recipes when PIP_CACHE_DIR is set.
# Parallel do_compile tasks flock on this directory so only one populates it.
OPENTRONS_APP_BUNDLE_PIP_BUILDENV = "${@'${PIP_CACHE_DIR}/../pip-buildenv' if (d.getVar('PIP_CACHE_DIR') or '').strip() else '${B}/pip-buildenv'}"

# Target package installs: default forces source builds for correct cross-arch.
# Set to empty in conf to allow binary wheels (experiment only).
OPENTRONS_APP_BUNDLE_PIP_NO_BINARY ??= ":all:"
OPENTRONS_APP_BUNDLE_PIP_NO_BINARY_ARG = "${@'--no-binary %s' % d.getVar('OPENTRONS_APP_BUNDLE_PIP_NO_BINARY').strip() if (d.getVar('OPENTRONS_APP_BUNDLE_PIP_NO_BINARY') or '').strip() else ''}"

PIP_ENVARGS := " \
   STAGING_INCDIR=${STAGING_INCDIR} \
   STAGING_LIBDIR=${STAGING_LIBDIR} \
   _PYTHON_SYSCONFIGDATA_NAME=_sysconfigdata__linux_x86_64-linux-gnu \
"

python do_rewrite_requirements() {
    # as-is, the requirements.txt generated from pip freeze has two problems with
    # how it encodes the monorepo dependency sections. first, they're editable,
    # which means they'll be in src/ somewhere; and second, they're going to have
    # their sources set to github references, so running pip install will download
    # the monorepo an extra time for each internal dep (and we already have it once!)
    # we're going to rewrite it to make the references to the monorepo files non-editable
    # and relative to a file directory locally
    reqsfile = d.getVar("B") + '/requirements-unfiltered.txt'
    with open(reqsfile) as reqsfile_obj:
        orig = reqsfile_obj.read().split('\n')
    condensed = []
    working = ''
    for line in orig:
        if not line.endswith('\\'):
            working += line.strip()
            condensed.append(working)
            working = ''
        else:
            working += line.strip()[:-1] + ' '
    if working: condensed.append(working)
    extras = d.getVar("OPENTRONS_APP_BUNDLE_EXTRAS")
    if extras:
        if ' ' in extras:
            condensed.extend(extras.split(' '))
        else:
            condensed.append(extras)
    internal = d.getVar("B") + '/requirements-condensed.txt'
    with open(internal, 'w') as internalobj:
        internalobj.write('\n'.join(condensed))
    stripped = [l for l in condensed if not l.strip().startswith('#')]
    pypi_outfile = d.getVar("B") + '/pypi.txt'
    local_outfile = d.getVar("B") + '/local.txt'
    pypi = []
    local = []
    for line in stripped:
        if not line: continue
        if ' ' in line:
             plainname = line.split(' ')[0]
        else:
             plainname = line
        bb.debug(1, 'Checking ' + plainname)

        if line.startswith('--index-url'): pypi.append(line)
        elif line.startswith('-e') or line.startswith('--editable') or (line.startswith('./') or line.startswith('../')):
            # an editable probably-local package
            if line.startswith('--editable'):
                working = line.split('--editable')[-1].strip()
            elif line.startswith('-e'):
                working = line.split('-e')[-1].strip()
            else:
                working = line.strip()
            if not working.startswith('.'):
                bb.debug(1, 'Skipping {}'.format(line))
                continue
            working = d.getVar('OPENTRONS_APP_BUNDLE_PROJECT_ROOT') + '/' + working
            local.append(working)
            bb.debug(1, 'Rewrote local path to ' + working)
        elif not (line.startswith('.') or line.startswith('../')) and not '://' in line:
            # This is a package from pypi; check if it's global
            first_nonalpha = [c for c in line if c in '=~^<>']
            pkgname = line.split(first_nonalpha[0])[0] if first_nonalpha else line
            if pkgname in d.getVar('OPENTRONS_APP_BUNDLE_USE_GLOBAL'):
                bb.debug(1, 'Using global version of {}'.format(pkgname))
                continue
            else:
                bb.debug(1, 'Keeping {}'.format(line))
                pypi.append(line)
        else:
            bb.debug(1, 'Keeping ' + line)
            pypi.append(line)
    with open(pypi_outfile, 'w') as pypi_outfile_obj:
         pypi_outfile_obj.write('\n'.join(pypi) + '\n')
    with open(local_outfile, 'w') as local_outfile_obj:
         local_outfile_obj.write('\n'.join(local) + '\n')
}

do_rewrite_requirements[vardeps] += " OPENTRONS_APP_BUNDLE_USE_GLOBAL OPENTRONS_APP_BUNDLE_EXTRAS "

addtask do_rewrite_requirements after do_configure before do_compile

CYCLONEDX_APPLICATION_SBOM_COMPONENT_FILENAME = "${PN}-sbom.cln.json"

do_configure:prepend () {
   mkdir -p ${OPENTRONS_APP_BUNDLE_PIP_BUILDENV}
   cd ${OPENTRONS_APP_BUNDLE_PROJECT_ROOT}
   bbplain "Getting dependencies in ${OPENTRONS_APP_BUNDLE_PROJECT_ROOT}"
   if [[ "${OPENTRONS_APP_BUNDLE_STRIP_HASHES}" = "no" ]] ; then
       HASHES=
   else
       HASHES="--no-hashes"
   fi
   if [[ "${OPENTRONS_APP_BUNDLE_PACKAGE_SOURCE}" -eq "uv" ]] ; then
      bbplain "Running uv export for group ${OPENTRONS_APP_BUNDLE_DEPENDENCY_GROUP} in ${OPENTRONS_APP_BUNDLE_PROJECT_ROOT}"
      ${HOSTTOOLS_DIR}/uv export \
          --format requirements.txt \
          --group ${OPENTRONS_APP_BUNDLE_DEPENDENCY_GROUP} \
          --no-dev \
          --all-extras \
          --no-annotate \
          ${HASHES} \
          --frozen \
          -o ${B}/requirements-unfiltered.txt
      bbplain "Running SBOM generation for group ${OPENTRONS_APP_BUNDLE_DEPENDENCY_GROUP} in ${OPENTRONS_APP_BUNDLE_PROJECT_ROOT}"
      ${HOSTTOOLS_DIR}/uv export \
          --format cyclonedx1.5 \
          --group ${OPENTRONS_APP_BUNDLE_DEPENDENCY_GROUP} \
          --no-dev \
          --all-extras \
          --no-annotate \
          ${HASHES} \
          --frozen \
          -o ${S}/${CYCLONEDX_APPLICATION_SBOM_COMPONENT_FILENAME}
   else
      bbplain "Running micropipenv requirements in ${OPENTRONS_APP_BUNDLE_PROJECT_ROOT}"
      ${PYTHON} -m micropipenv requirements \
          --method ${OPENTRONS_APP_BUNDLE_PACKAGE_SOURCE} \
          --no-dev ${HASHES} \
      > ${B}/requirements-unfiltered.txt
   fi
   python_pyo3_do_configure
   cargo_common_do_configure
}

do_configure[vardeps] += "OPENTRONS_APP_BUNDLE_STRIP_HASHES OPENTRONS_APP_BUNDLE_PROJECT_ROOT"

PIP_ARGS := "--no-compile \
             ${OPENTRONS_APP_BUNDLE_PIP_NO_BINARY_ARG} \
             --progress-bar off \
             --force-reinstall \
             --no-deps \
             --no-build-isolation \
             -t ${OPENTRONS_APP_BUNDLE_SOURCE_VENV}"

do_compile () {
   # Host buildenv install may use the shared pip cache (single writer via flock).
   shared_pip_cache_args=""
   if [ -n "${PIP_CACHE_DIR}" ]; then
      mkdir -p "${PIP_CACHE_DIR}"
      shared_pip_cache_args="--cache-dir ${PIP_CACHE_DIR}"
      bbnote "Shared pip cache at ${PIP_CACHE_DIR} (buildenv + post-merge only)"
   fi

   # Per-recipe cache for the parallel package installs so six servers do not
   # contend on one pip cache directory.
   private_pip_cache="${B}/pip-cache"
   mkdir -p "${private_pip_cache}"
   if [ -n "${PIP_CACHE_DIR}" ] && [ -d "${PIP_CACHE_DIR}" ]; then
      # Same-filesystem hardlink seed: fast reads, no shared writers during install.
      cp -aln "${PIP_CACHE_DIR}/." "${private_pip_cache}/" 2>/dev/null || true
   fi
   private_pip_cache_args="--cache-dir ${private_pip_cache}"
   bbnote "Using private pip cache at ${private_pip_cache}"

   pip_buildenv="${OPENTRONS_APP_BUNDLE_PIP_BUILDENV}"
   mkdir -p "${pip_buildenv}"
   bbnote "Using pip buildenv at ${pip_buildenv}"

   # Serialize population of a shared host buildenv across parallel recipes.
   buildenv_spec="hatchling==1.33.0 \
                  hatch-vcs==0.5.0 \
                  hatch-vcs-tunable==0.0.1a3 \
                  hatch-dependency-coversion==0.0.1a4 \
                  hatch-fancy-pypi-readme==25.1.0 \
                  flit==3.12.0 \
                  flit-core==3.12.0 \
                  flit-scm==1.7.0 \
                  setuptools==84.2.1 \
                  setuptools-scm[toml]==10.3.4 \
                  wheel==0.48.0 \
                  expandvars==1.1.2 \
                  cython==3.3.1 \
                  setuptools_rust==1.12.1 \
                  maturin==1.16.0 \
                  typing-extensions==4.16.0 \
                  poetry-core==2.5.0 \
                  pdm-backend==2.5.0\
                 "
   (
      flock 200
      if [ ! -f "${pip_buildenv}/.opentrons-pip-buildenv-complete" ] || \
         [ "$(cat "${pip_buildenv}/.opentrons-pip-buildenv-complete")" != "${buildenv_spec}" ]; then
         bbnote "Installing host pip build tooling into ${pip_buildenv}"
         ${PYTHON} -m pip install \
            --force-reinstall \
            --upgrade \
            ${shared_pip_cache_args} \
            -t ${pip_buildenv} \
            ${buildenv_spec}
         printf '%s\n' "${buildenv_spec}" > "${pip_buildenv}/.opentrons-pip-buildenv-complete"
      else
         bbnote "Reusing existing pip buildenv at ${pip_buildenv}"
      fi
   ) 200>"${pip_buildenv}.lock"

   bbnote "Installing pypi packages with build env $(${PYTHON} -m pip freeze)"

   PATH=${pip_buildenv}/bin/:${PATH} ${PIP_ENVARGS} PYTHONPATH=${pip_buildenv}:${PYTHONPATH} ${PYTHON} -m pip install \
      ${private_pip_cache_args} \
      ${PIP_ARGS} \
      -r ${B}/pypi.txt \


   bbnote "Building and installing local packages"

   PATH=${pip_buildenv}/bin/:${PATH} ${PIP_ENVARGS} ${OPENTRONS_APP_BUNDLE_EXTRA_PIP_ENVARGS_LOCAL} PYTHONPATH=${pip_buildenv}:${PYTHONPATH} ${PYTHON} -m pip install \
      ${private_pip_cache_args} \
      -r ${B}/local.txt \
      ${PIP_ARGS} \


   bbnote "Building and installing true source packages"

   PATH=${pip_buildenv}/bin/:${PATH} ${PIP_ENVARGS} ${OPENTRONS_APP_BUNDLE_EXTRA_PIP_ENVARGS_LOCAL} PYTHONPATH=${pip_buildenv}:${PYTHONPATH} ${PYTHON} -m pip install \
      ${private_pip_cache_args} \
      ${OPENTRONS_APP_BUNDLE_PROJECT_ROOT} \
      ${PIP_ARGS} \


   # Merge this recipe's pip downloads into the shared cache for S3 / later runs.
   if [ -n "${PIP_CACHE_DIR}" ]; then
      (
         flock 200
         mkdir -p "${PIP_CACHE_DIR}"
         cp -a "${private_pip_cache}/." "${PIP_CACHE_DIR}/"
      ) 200>"${PIP_CACHE_DIR}.lock"
      bbnote "Merged private pip cache into ${PIP_CACHE_DIR}"
   fi

   bbnote "Done installing python packages"
}

do_compile[vardeps] += "OPENTRONS_APP_BUNDLE_EXTRA_PIP_ENVARGS_LOCAL PIP_CACHE_DIR OPENTRONS_APP_BUNDLE_PIP_NO_BINARY"
do_compile[dirs] += " ${OPENTRONS_APP_BUNDLE_SOURCE_VENV}"

do_install () {
   cd ${OPENTRONS_APP_BUNDLE_SOURCE_VENV}
   install -d ${D}${OPENTRONS_APP_BUNDLE_DIR}
   find . -type d -not -wholename ./bin* -not -wholename ./Misc*  \
        -exec install -d "${D}${OPENTRONS_APP_BUNDLE_DIR}/{}" \;
   find . -type f -not -wholename ./bin/**/* -not -wholename ./Misc/**/* \
        -exec install "{}" "${D}${OPENTRONS_APP_BUNDLE_DIR}/{}" \;
   install -d ${DEPLOY_DIR}/cyclonedx-export
   install ${S}/${CYCLONEDX_APPLICATION_SBOM_COMPONENT_FILENAME} ${DEPLOY_DIR}/cyclonedx-export/${CYCLONEDX_APPLICATION_SBOM_COMPONENT_FILENAME}
}


FILES:${PN} = "${OPENTRONS_APP_BUNDLE_DIR} opentrons_versions"

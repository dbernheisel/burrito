defmodule Burrito.Steps.Patch.RecompileNIFs do
  alias Burrito.Builder.Context
  alias Burrito.Builder.Log
  alias Burrito.Builder.Step
  alias Burrito.Builder.Target

  @behaviour Step

  @impl Step
  def execute(%Context{} = context) do
    cflags = Keyword.get(context.target.qualifiers, :nif_cflags, "")
    cxxflags = Keyword.get(context.target.qualifiers, :nif_cxxflags, "")
    nif_env = Keyword.get(context.target.qualifiers, :nif_env, [])
    nif_make_args = Keyword.get(context.target.qualifiers, :nif_make_args, [])
    skip_nifs? = Keyword.get(context.target.qualifiers, :skip_nifs, false)

    if context.target.cross_build and not skip_nifs? do
      triplet = Target.make_triplet(context.target)

      {:local_unpacked, path: erts_location} = context.target.erts_source

      nif_sniff()
      |> Enum.each(fn dep ->
        maybe_recompile_nif(
          dep,
          context.work_dir,
          erts_location,
          triplet,
          cflags,
          cxxflags,
          nif_env,
          nif_make_args
        )
      end)
    end

    context
  end

  def nif_sniff() do
    paths = Mix.Project.deps_paths() |> Enum.filter(fn {name, _} -> name != :burrito end)

    Enum.map(paths, fn {dep_name, path} ->
      nif_type =
        Mix.Project.in_project(dep_name, path, fn module ->
          cond do
            elixir_make?(module) -> :elixir_make
            rebar3_nif?(path) -> :rebar3
            true -> false
          end
        end)

      {dep_name, path, nif_type}
    end)
  end

  defp elixir_make?(module) do
    module && Keyword.has_key?(module.project(), :compilers) &&
      Enum.member?(module.project()[:compilers], :elixir_make)
  end

  defp rebar3_nif?(dep_path) do
    File.dir?(Path.join(dep_path, "c_src")) && has_rebar3_nif_config?(dep_path)
  end

  defp has_rebar3_nif_config?(dep_path) do
    case consult_rebar_config(dep_path) do
      {:ok, terms} ->
        has_port_specs?(terms) || has_nif_hooks?(terms)

      {:error, _} ->
        # rebar.config may not exist or may not be consultable (e.g. rebar.config.script-only deps)
        File.exists?(Path.join(dep_path, "rebar.config.script"))
    end
  end

  defp consult_rebar_config(dep_path) do
    dep_path
    |> Path.join("rebar.config")
    |> String.to_charlist()
    |> :file.consult()
  end

  defp has_port_specs?(terms) do
    Enum.any?(terms, fn
      {:port_specs, [_ | _]} -> true
      _ -> false
    end)
  end

  defp has_nif_hooks?(terms) do
    Enum.any?(terms, fn
      {:pre_hooks, hooks} ->
        Enum.any?(hooks, fn
          {_arch, :compile, cmd} ->
            cmd_str = to_string(cmd)
            String.contains?(cmd_str, "make") || String.contains?(cmd_str, "nif")

          _ ->
            false
        end)

      {:provider_hooks, hooks} ->
        pre = Keyword.get(hooks, :pre, [])

        Enum.any?(pre, fn
          {:compile, {pc_mod, :compile}} when pc_mod in [:pc, ~c"pc"] -> true
          {:compile, {:pc, _}} -> true
          _ -> false
        end)

      _ ->
        false
    end)
  end

  defp maybe_recompile_nif({_, _, false}, _, _, _, _, _, _, _), do: :no_nif

  defp maybe_recompile_nif(
         {dep, path, :elixir_make},
         release_working_path,
         erts_path,
         cross_target,
         extra_cflags,
         extra_cxxflags,
         extra_env,
         extra_make_args
       ) do
    dep = Atom.to_string(dep)

    Log.info(
      :step,
      "Going to recompile NIF for cross-build (elixir_make): #{dep} -> #{cross_target}"
    )

    output_priv_dir = find_release_lib_dir(release_working_path, dep)

    _ = System.cmd("make", ["clean"], cd: path, stderr_to_stdout: true, into: IO.stream())

    erts_env = erts_make_env(erts_path)

    build_result =
      System.cmd("make", ["all", "--always-make"] ++ extra_make_args,
        cd: path,
        stderr_to_stdout: true,
        env:
          zig_make_env(
            output_priv_dir,
            cross_target,
            extra_cflags,
            extra_cxxflags,
            erts_env,
            extra_env
          ),
        into: IO.stream()
      )

    handle_build_result(build_result, dep, cross_target, output_priv_dir)
  end

  defp maybe_recompile_nif(
         {dep, path, :rebar3},
         release_working_path,
         erts_path,
         cross_target,
         extra_cflags,
         extra_cxxflags,
         extra_env,
         _extra_make_args
       ) do
    dep_str = Atom.to_string(dep)

    Log.info(
      :step,
      "Going to recompile NIF for cross-build (rebar3): #{dep_str} -> #{cross_target}"
    )

    output_priv_dir = find_release_lib_dir(release_working_path, dep_str)

    if output_priv_dir do
      erts_env = erts_make_env(erts_path)

      compile_rebar3_nif(
        dep_str,
        path,
        output_priv_dir,
        erts_env,
        cross_target,
        extra_cflags,
        extra_cxxflags,
        extra_env
      )
    else
      Log.warning(:step, "Skipping #{dep_str}: not found in release lib directory")
    end
  end

  defp compile_rebar3_nif(
         dep,
         source_path,
         output_priv_dir,
         erts_env,
         cross_target,
         extra_cflags,
         extra_cxxflags,
         extra_env
       ) do
    rebar3_path = find_rebar3()

    Log.info(:step, "Using rebar3 at #{rebar3_path} to recompile #{dep}")

    # Clean all build artifacts: rebar3's _build/, Makefile _build/ dirs under c_src/,
    # and stale .o files. The pc plugin skips recompilation if .o files already exist,
    # so we must remove them to ensure cross-compiled objects are produced.
    File.rm_rf!(Path.join(source_path, "_build"))
    File.rm_rf!(Path.join(source_path, "c_src/_build"))

    Path.join(source_path, "c_src/**/*.o")
    |> Path.wildcard()
    |> Enum.each(&File.rm!/1)

    # Build environment: override CC/CXX/AR/RANLIB to use zig for cross-compilation
    # rebar3 (and the pc plugin / pre_hooks) will pick these up
    cc = "zig cc -target #{cross_target} #{extra_cflags}"
    cxx = "zig c++ -target #{cross_target} #{extra_cxxflags}"

    # Set REBAR_TARGET_ARCH so the pc plugin's architecture regex filtering
    # applies target-appropriate flags instead of host-platform flags.
    # Without this, building on macOS injects -bundle -flat_namespace -undefined suppress
    # into DRV_LDFLAGS, which breaks Linux/Windows cross-compilation.
    erts_env_map = Map.new(erts_env)

    # For Linux targets, create a pkg-config wrapper that prevents host-platform
    # library paths from leaking into the build. The wrapper creates stub .so
    # files for each -l flag so the linker generates proper ELF NEEDED entries,
    # which are resolved at runtime from the target system's real libraries.
    linux_target? = String.contains?(cross_target, "linux")

    {pkg_config_env, ldflags} =
      if linux_target? do
        {wrapper, stub_dir} = create_cross_pkg_config_wrapper(cross_target, source_path)
        {[{"PKG_CONFIG", wrapper}], "-shared -L#{stub_dir} -Wl,--no-as-needed"}
      else
        {[], "-shared -Wl,-undefined=dynamic_lookup"}
      end

    build_env =
      [
        {"CC", cc},
        {"CXX", cxx},
        {"AR", "zig ar"},
        {"RANLIB", "zig ranlib"},
        # Set CFLAGS/CXXFLAGS to prevent Makefiles using ?= from injecting
        # host-specific flags (e.g. -arch arm64 on macOS)
        {"CFLAGS", "-O2 -fPIC -I#{erts_env_map["ERTS_INCLUDE_DIR"]} #{extra_cflags}"},
        {"CXXFLAGS", "-O2 -fPIC -I#{erts_env_map["ERTS_INCLUDE_DIR"]} #{extra_cxxflags}"},
        {"LDFLAGS", ldflags},
        {"REBAR_TARGET_ARCH", cross_target},
        {"REBAR_BARE_COMPILER_OUTPUT_DIR", Path.join(source_path, "_build/burrito/lib")},
        {"REBAR_CONFIG", Path.join(source_path, "rebar.config")}
      ] ++ pkg_config_env ++ erts_env ++ extra_env

    Log.info(:step, "Running: rebar3 compile for #{dep} (target: #{cross_target})")

    {_output, exit_code} =
      System.cmd(
        rebar3_path,
        ["bare", "compile", "--paths", Path.join(source_path, "_build/burrito/lib/*/ebin")],
        cd: source_path,
        stderr_to_stdout: true,
        env: build_env,
        into: IO.stream()
      )

    if exit_code != 0 do
      Log.error(:step, "rebar3 compile failed for #{dep}")
      exit(1)
    end

    # Copy the compiled NIF artifacts from the rebar3 build output into the release
    copy_nif_artifacts(dep, source_path, output_priv_dir, cross_target)

    Log.info(:step, "Successfully re-built #{dep} (rebar3) for #{cross_target}!")
  end

  defp copy_nif_artifacts(dep, source_path, output_priv_dir, cross_target) do
    # rebar3 with the pc plugin outputs to _build/burrito/lib/<dep>/priv/.
    # pre_hooks-based deps (Makefile) copy artifacts to the dep's own priv/.
    # Prefer the rebar3 build output; fall back to dep priv/ only if needed.
    # pc plugin outputs to _build/burrito/lib/priv/ (no dep subdirectory)
    rebar3_priv = Path.join([source_path, "_build", "burrito", "lib", "priv"])
    dep_priv = Path.join(source_path, "priv")

    src_priv =
      cond do
        has_nif_artifacts?(rebar3_priv) -> rebar3_priv
        has_nif_artifacts?(dep_priv) -> dep_priv
        true -> nil
      end

    if src_priv do
      dest_priv_dir = Path.join(output_priv_dir, "priv")

      Path.wildcard(Path.join(src_priv, "**/*.{so,dll,dylib}"))
      |> Enum.each(fn nif_file ->
        relative = Path.relative_to(nif_file, src_priv)
        dest_file = maybe_rename_nif_for_windows(relative, cross_target)
        dest_path = Path.join(dest_priv_dir, dest_file)
        File.mkdir_p!(Path.dirname(dest_path))
        File.cp!(nif_file, dest_path)
        Log.info(:step, "Copied #{nif_file} -> #{dest_path}")
      end)
    else
      Log.warning(:step, "No NIF artifacts found for #{dep} after rebar3 compile")
    end
  end

  defp has_nif_artifacts?(dir) do
    File.dir?(dir) && Path.wildcard(Path.join(dir, "**/*.{so,dll,dylib}")) != []
  end

  defp create_cross_pkg_config_wrapper(cross_target, source_path) do
    stub_dir = Path.join(source_path, "_build/burrito_cross_stubs")
    File.mkdir_p!(stub_dir)

    wrapper_path = Path.join(source_path, "_build/burrito_pkg_config")

    # Shell wrapper that intercepts pkg-config --libs calls to:
    # 1. Strip host -L paths (e.g. /opt/homebrew/...) that point to incompatible libraries
    # 2. Create minimal stub .so files for each -l flag so the linker generates NEEDED entries
    # 3. Return -L<stub_dir> with the original -l flags
    # For --cflags, the host headers are passed through (C headers are generally portable)
    wrapper = """
    #!/bin/sh
    REAL_PKG_CONFIG=$(command -v pkg-config 2>/dev/null)
    if [ -z "$REAL_PKG_CONFIG" ]; then exit 1; fi

    LIBS_MODE=false
    for arg in "$@"; do
      case "$arg" in --libs|--libs-only-l|--libs-only-L) LIBS_MODE=true ;; esac
    done

    OUTPUT=$("$REAL_PKG_CONFIG" "$@" 2>/dev/null)
    RC=$?

    if [ "$LIBS_MODE" = "true" ]; then
      NEW_OUTPUT=""
      for flag in $OUTPUT; do
        case "$flag" in
          -l*)
            LIB_NAME=$(echo "$flag" | sed 's/^-l//')
            STUB_SO="#{stub_dir}/lib${LIB_NAME}.so"
            if [ ! -f "$STUB_SO" ]; then
              echo "int _stub = 0;" | zig cc -target #{cross_target} -shared -Wl,-soname,"lib${LIB_NAME}.so.0" -o "$STUB_SO" -xc - 2>/dev/null
            fi
            NEW_OUTPUT="$NEW_OUTPUT $flag"
            ;;
          -L*) ;;
          *) NEW_OUTPUT="$NEW_OUTPUT $flag" ;;
        esac
      done
      echo "-L#{stub_dir} -Wl,--no-as-needed $NEW_OUTPUT"
    else
      echo "$OUTPUT"
    fi
    exit $RC
    """

    File.write!(wrapper_path, wrapper)
    File.chmod!(wrapper_path, 0o755)

    Log.info(:step, "Created cross-compilation pkg-config wrapper at #{wrapper_path}")

    {wrapper_path, stub_dir}
  end

  defp find_rebar3() do
    Mix.Rebar.local_rebar_path(:rebar3) ||
      Mix.Rebar.env_rebar_path(:rebar3) ||
      System.find_executable("rebar3") ||
      (Log.error(:step, "rebar3 not found. Install it with: mix local.rebar --force") && exit(1))
  end

  defp maybe_rename_nif_for_windows(filename, cross_target) do
    if String.contains?(cross_target, "windows") do
      String.replace_trailing(filename, ".so", ".dll")
    else
      filename
    end
  end

  defp find_release_lib_dir(release_working_path, dep) do
    Path.join(release_working_path, ["lib/#{dep}*/"])
    |> Path.expand()
    |> Path.wildcard()
    |> List.first()
  end

  defp zig_make_env(
         output_priv_dir,
         cross_target,
         extra_cflags,
         extra_cxxflags,
         erts_env,
         extra_env
       ) do
    [
      {"MIX_APP_PATH", output_priv_dir},
      {"RANLIB", "zig ranlib"},
      {"AR", "zig ar"},
      {"CC",
       "zig cc -target #{cross_target} -O2 -dynamic -shared -Wl,-undefined=dynamic_lookup #{extra_cflags}"},
      {"CXX",
       "zig c++ -target #{cross_target} -O2 -dynamic -shared -Wl,-undefined=dynamic_lookup #{extra_cxxflags}"}
    ] ++ erts_env ++ extra_env
  end

  defp handle_build_result(build_result, dep, cross_target, output_priv_dir) do
    case build_result do
      {_, 0} ->
        Log.info(:step, "Successfully re-built #{dep} for #{cross_target}!")

        src_priv_files =
          Path.join(output_priv_dir, ["priv/*"]) |> Path.expand() |> Path.wildcard()

        final_output_priv_dir = Path.join(output_priv_dir, "priv")

        Enum.each(src_priv_files, fn file ->
          file_name = Path.basename(file)
          new_file_name = maybe_rename_nif_for_windows(file_name, cross_target)

          if new_file_name != file_name do
            dst_fullpath = Path.join(final_output_priv_dir, new_file_name)
            Log.info(:step, "#{file} -> #{dst_fullpath}")
            File.rename!(file, dst_fullpath)
          end
        end)

      {_output, _non_zero} ->
        Log.error(:step, "Failed to rebuild #{dep} for #{cross_target}!")
        exit(1)
    end
  end

  defp erts_make_env(erts_path) do
    ei_include =
      Path.join(erts_path, ["otp*/", "usr/", "include/"])
      |> Path.expand()
      |> Path.wildcard()
      |> List.first()

    ei_lib =
      Path.join(erts_path, ["otp*/", "usr/", "lib/"])
      |> Path.expand()
      |> Path.wildcard()
      |> List.first()

    erts_include =
      Path.join(erts_path, ["otp*/", "erts*/", "include/"])
      |> Path.expand()
      |> Path.wildcard()
      |> List.first()

    [
      {"ERL_EI_INCLUDE_DIR", ei_include},
      {"ERL_EI_LIBDIR", ei_lib},
      {"ERL_INTERFACE_INCLUDE_DIR", ei_include},
      {"ERL_INTERFACE_LIB_DIR", ei_lib},
      {"ERTS_INCLUDE_DIR", erts_include}
    ]
  end
end

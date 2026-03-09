v = Mix.Project.config[:version]
IO.inspect v, label: "\n\nVersion under test"

env = Application.get_env(:memelex, :environment)

# Ensure we're using the test memex directory
unless String.contains?(env.memex_directory, "test") do
  raise "Invalid test Memex directory: #{env.memex_directory}. Must contain 'test' in path."
end

# pre-test setup
IO.puts "re-creating test Memex environment at #{env.memex_directory}..."
File.rm_rf!(env.memex_directory)
File.mkdir_p!(env.memex_directory)

# The default Elixir behaviour is to start the application
# before running all tests. In this case, we need to create
# the test environment first - so we do that above, and then
# start the application here.
# https://virviil.github.io/2016/10/26/elixir-testing-without-starting-supervision-tree/
# https://groups.google.com/g/elixir-lang-talk/c/YCWfXQMRL1Y/m/uWuu777cLO4J

Application.ensure_all_started(:memelex)

ExUnit.start()

IO.puts "Tests complete."
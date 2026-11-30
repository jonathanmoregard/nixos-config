CACHE_PUBLISHER_SRC=@cache_publisher_py@ \
  python3 -W error::ResourceWarning @test_publisher_py@ -v
touch $out

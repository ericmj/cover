defmodule Sample.Kept do
  defmacro __using__(_opts) do
    quote location: :keep do
      def kept(x) do
        x + 1
      end

      def kept_unused do
        :unused
      end

      def handle(:known), do: :known
    end
  end
end

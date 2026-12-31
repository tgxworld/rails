# frozen_string_literal: true

module ActionDispatch
  module Journey # :nodoc:
    module GTG # :nodoc:
      class Simulator # :nodoc:
        STATIC_TOKENS = Array.new(64)
        STATIC_TOKENS[".".ord] = "."
        STATIC_TOKENS["/".ord] = "/"
        STATIC_TOKENS["?".ord] = "?"
        STATIC_TOKENS.freeze

        INITIAL_STATE = [0, nil].freeze

        attr_reader :tt

        def initialize(transition_table)
          @tt = transition_table
          @string_states = transition_table.string_states
          @stdparam_states = transition_table.stdparam_states
          @single_token_regexps, @deferred_candidates, @can_defer =
            build_regexp_dispatch(transition_table)
        end

        def memos(string, &block)
          return fallback_memos(string, &block) unless @can_defer

          state = [0]
          candidates = nil
          pos = 0
          eos = string.bytesize

          while pos < eos && !state.empty?
            start_index = pos
            pos += 1

            if (token = STATIC_TOKENS[string.getbyte(start_index)])
              token_matches_default = false
            else
              while pos < eos && STATIC_TOKENS[string.getbyte(pos)].nil?
                pos += 1
              end

              token = string.byteslice(start_index, pos - start_index)
              token_matches_default = true
            end

            next_states = []
            i = 0
            state_count = state.size
            while i < state_count
              s = state[i]

              if token_matches_default
                if std_state = @stdparam_states[s]
                  next_states << std_state
                end

                if regexps = @single_token_regexps[s]
                  regexps.each do |re, to|
                    next_states << to if re.match?(token)
                  end
                end
              end

              if strings = @string_states[s]
                if next_s = strings[token]
                  next_states << next_s
                end
              end

              if deferred = @deferred_candidates[s]
                (candidates ||= []).concat(deferred)
              end

              i += 1
            end

            next_states.uniq! if next_states.size > 1
            state = next_states
          end

          acceptance_states = []
          state.each do |state_id|
            if memos = tt.memo(state_id)
              acceptance_states.concat(memos)
            end
          end

          if candidates
            seen = {}.compare_by_identity
            acceptance_states.each { |memo| seen[memo] = true }

            candidates.each do |route|
              next if seen[route]
              seen[route] = true

              if route.path.match?(string)
                acceptance_states << route
              end
            end
          end

          acceptance_states.empty? ? yield : acceptance_states
        end

        private
          def fallback_memos(string)
            state = INITIAL_STATE

            pos = 0
            eos = string.bytesize

            while pos < eos && !state.empty?
              start_index = pos
              pos += 1

              if (token = STATIC_TOKENS[string.getbyte(start_index)])
                state = tt.move(state, string, token, start_index, false)
              else
                while pos < eos && STATIC_TOKENS[string.getbyte(pos)].nil?
                  pos += 1
                end

                token = string.byteslice(start_index, pos - start_index)
                state = tt.move(state, string, token, start_index, true)
              end
            end

            acceptance_states = []
            states_count = state.size
            i = 0
            while i < states_count
              if state[i + 1].nil?
                s = state[i]
                if memos = tt.memo(s)
                  acceptance_states.concat(memos)
                end
              end
              i += 2
            end

            acceptance_states.empty? ? yield : acceptance_states
          end

          def build_regexp_dispatch(transition_table)
            single_token = {}
            deferred = {}
            can_defer = true

            transition_table.regexp_states.each do |from, edges|
              single_edges = nil
              deferred_targets = nil

              edges.each do |re, to|
                next if to.nil?

                if single_token_regexp?(re)
                  (single_edges ||= {})[re] = to
                else
                  (deferred_targets ||= []) << to
                end
              end

              single_token[from] = single_edges.freeze if single_edges

              if deferred_targets
                routes = reachable_memos(transition_table, deferred_targets)
                if routes.all? { |memo| memo.respond_to?(:path) }
                  deferred[from] = routes.freeze unless routes.empty?
                else
                  can_defer = false
                end
              end
            end

            [single_token.freeze, deferred.freeze, can_defer]
          end

          def reachable_memos(transition_table, start_states)
            visited = {}
            queue = []
            start_states.each do |s|
              unless visited[s]
                visited[s] = true
                queue << s
              end
            end

            memos = []
            seen_memos = {}.compare_by_identity

            string_states = transition_table.string_states
            stdparam_states = transition_table.stdparam_states
            regexp_states = transition_table.regexp_states

            until queue.empty?
              s = queue.shift

              if state_memos = transition_table.memo(s)
                state_memos.each do |memo|
                  unless seen_memos[memo]
                    seen_memos[memo] = true
                    memos << memo
                  end
                end
              end

              if std_state = stdparam_states[s]
                unless visited[std_state]
                  visited[std_state] = true
                  queue << std_state
                end
              end

              if strings = string_states[s]
                strings.each_value do |next_s|
                  unless visited[next_s]
                    visited[next_s] = true
                    queue << next_s
                  end
                end
              end

              if regexps = regexp_states[s]
                regexps.each_value do |next_s|
                  if next_s && !visited[next_s]
                    visited[next_s] = true
                    queue << next_s
                  end
                end
              end
            end

            memos
          end

          def single_token_regexp?(regexp)
            return false if regexp.match?("")

            source = regexp.source
            return false unless source.ascii_only?
            return false unless source.start_with?("\\A") && source.end_with?("\\Z")

            body = source.byteslice(2, source.bytesize - 4)
            i = 0
            len = body.bytesize
            paren_depth = 0

            while i < len
              case body[i]
              when "["
                i += 1
                return false if i >= len || body[i] == "^"

                cls_start = i
                closed = false
                while i < len
                  c = body[i]
                  if c == "]"
                    closed = true
                    break
                  elsif c == "[" || c == "\n" || c == "\r"
                    return false
                  elsif c == "\\"
                    return false if i + 1 >= len

                    case body[i + 1]
                    when "d", "w", "h", "-", "_", "\\"
                      i += 2
                    else
                      return false
                    end
                  else
                    i += 1
                  end
                end
                return false unless closed

                cls = body.byteslice(cls_start, i - cls_start)
                return false if cls.empty?

                char_re = Regexp.new("\\A[#{cls}]\\z", regexp.options)
                return false if char_re.match?(".") || char_re.match?("/") || char_re.match?("?") || char_re.match?("\n")

                i += 1
              when "\\"
                return false if i + 1 >= len

                case body[i + 1]
                when "d", "w", "h", "-", "_"
                  i += 2
                else
                  return false
                end
              when "("
                paren_depth += 1
                if body[i + 1] == "?"
                  colon = body.index(":", i + 2)
                  return false unless colon && /\A[imxdau-]*\z/.match?(body.byteslice(i + 2, colon - i - 2))

                  i = colon + 1
                else
                  i += 1
                end
              when ")"
                paren_depth -= 1
                return false if paren_depth < 0

                i += 1
              when "|"
                return false if paren_depth == 0

                i += 1
              when "+", "*", "?", "-", "_", "%"
                i += 1
              when "{"
                close = body.index("}", i + 1)
                return false unless close && /\A\d+(?:,\d*)?\z/.match?(body.byteslice(i + 1, close - i - 1))

                i = close + 1
              when "0".."9", "A".."Z", "a".."z"
                i += 1
              else
                return false
              end
            end

            paren_depth == 0
          rescue RegexpError
            false
          end
      end
    end
  end
end
